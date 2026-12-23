#!/usr/bin/env bash
# ==============================================================================
# WSO2 API Manager - Application Provisioning Helper (REST)
#
# Creates (or reuses) a Developer Portal application, subscribes one or more
# APIs to it, generates API-bound API keys (APIM 4.7 model) and associates each
# key with the application.
#
# Why REST: apictl 4.7.x has no `add app` / `subscribe` commands, so these
# operations are only available through the Developer Portal REST API v3.
#
# Reference: .agent-files/out/wso2-app-subscription-apikey-api-research.md
# ==============================================================================

set -uo pipefail

# ANSI Color Codes
declare -r WHITE="\033[0m"
declare -r RED="\033[1;31m"
declare -r GREEN="\033[1;32m"
declare -r YELLOW="\033[1;33m"
declare -r BLUE="\033[1;34m"
declare -r CYAN="\033[1;36m"
declare -r BOLD="\033[1m"

# Script Directory and Workspace Paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${SCRIPT_DIR}/out"
AGENT_OUT_DIR="${SCRIPT_DIR}/../../.agent-files/out"

# Default Configuration
BASE_URL=""
ENV_FILE="${WSO2_ENV_FILE:-${SCRIPT_DIR}/.env}"
ENV_LOADED="false"
ENV_LABEL=""
APP_NAME=""
APP_TIER="Unlimited"          # fixed by design: rate limits are enforced at subscription tier
APP_DESCRIPTION=""
APP_TOKEN_TYPE="OAUTH"
API_SPECS=()
SUB_TIER="Unlimited"
KEY_NAME=""
KEY_TYPE="PRODUCTION"
KEY_VALIDITY=""
ROTATE_KEY="false"
SKIP_SUBSCRIPTION="false"
SKIP_ASSOCIATION="false"
DRY_RUN="false"
INSECURE="true"
VERBOSE="false"
NON_INTERACTIVE="false"

# Credentials
WSO2_USER="${WSO2_USER:-}"
WSO2_PASSWORD="${WSO2_PASSWORD:-}"
ACCESS_TOKEN="${ACCESS_TOKEN:-}"

# Runtime state
CURL_TLS=(-k)
RESP_BODY=""
RESP_CODE=""

# DevPortal list endpoints are inconsistent across builds: some return
# {count,list}, others return a raw JSON array. Normalise both to an array.
LIST_PREFIX='if type == "array" then . elif type == "object" then (.list // []) else [] end'

# Counters
COUNT_APIS=0
SUMMARY_KEYS=()
COUNT_OK=0
COUNT_FAILED=0

# ------------------------------------------------------------------------------
# Logging
# ------------------------------------------------------------------------------
log() {
    local level="$1"
    local message="$2"
    case "$level" in
        success) echo -e "${GREEN}✔️  ${message}${WHITE}" ;;
        failure) echo -e "${RED}❌ ${message}${WHITE}" >&2 ;;
        progress) echo -e "${YELLOW}🚀 ${message}${WHITE}" ;;
        info) echo -e "${CYAN}ℹ️  ${message}${WHITE}" ;;
        warn) echo -e "${YELLOW}⚠️  ${message}${WHITE}" ;;
        header) echo -e "${BOLD}${BLUE}${message}${WHITE}" ;;
        *) echo -e "${message}" ;;
    esac
}

show_help() {
    cat <<EOF
==============================================================================
⚓ WSO2 Application / Subscription / API Key Provisioner ⚓
Developer Portal REST API v3 (APIM 4.7 API-bound API keys)
==============================================================================

Usage:
  ./create-app-and-keys.sh --base-url <url> --app <name> --api <name:version> [options]

Connection Options:
  -b, --base-url <url>          Control plane base URL (e.g. https://devapi-cp.example.com)
  -e, --env <label>             Environment label, used for audit output only
      --token <bearer>          Use an existing OAuth2 bearer token (skips DCR login)
  -u, --user <username>         Portal user for DCR + password grant (or \$WSO2_USER)
  -p, --password <password>     Portal password (or \$WSO2_PASSWORD; prompted if omitted)
      --secure                  Enforce strict TLS verification (default: -k)
      --env-file <path>         Alternate .env file (default: <script dir>/.env)

Environment File:
  Loaded automatically from <script dir>/.env when present. Recognised keys:
    APIM_BASE_URL  / WSO2_BASE_URL
    APIM_USERNAME  / WSO2_USER
    APIM_PASSWORD  / WSO2_PASSWORD
  Precedence: CLI flags > existing environment variables > .env file.
  Anything still missing is prompted for (credential prompts are skipped in
  -y mode, which fails instead of hanging).

Application Options:
  -a, --app <name>              Application name (created if missing, reused if present)
      --app-description <text>  Application description
      --token-type <type>       OAUTH | JWT (default: OAUTH)

Subscription Options:
      --api <name:version>      API to subscribe (repeatable, e.g. --api pizza:v1.0.0)
      --api-tier <tier>         Subscription throttling policy (default: Unlimited)
      --skip-subscription       Do not create subscriptions (subscriptionless APIs)

API Key Options:
      --key-name <name>         API key name (default: application name)
      --key-type <type>         PRODUCTION | SANDBOX (default: PRODUCTION)
      --validity <seconds>      Key validity period (omit for no expiry)
      --rotate                  Regenerate the key if one with the same name exists
      --skip-association        Do not associate generated keys with the application

Execution Options:
      --dry-run                 Print the planned operations, no network calls
  -y, --yes                     Non-interactive confirmation
      --verbose                 Dump HTTP request/response details
  -h, --help                    Show this help manual

Examples:
  # Provision an application with two API subscriptions and one key each
  ./create-app-and-keys.sh -b https://devapi-cp.example.com \\
      -u admin -a payment-consumer \\
      --api payment-gateway-internal:v1rc --api payment-gateway:v1alpha \\
      --api-tier Unlimited --key-type PRODUCTION

  # Reuse an existing token, rotate keys, sandbox keys
  ./create-app-and-keys.sh -b https://devapi-cp.example.com --token "\$TOKEN" \\
      -a payment-consumer --api payment-gateway-internal:v1rc \\
      --rotate --key-type SANDBOX

  # Dry-run inspection
  ./create-app-and-keys.sh -b https://devapi-cp.example.com -a demo \\
      --api pizza:v1.0.0 --dry-run

Notes:
  * API keys generated here are API-bound (APIM 4.7+). One key per API.
  * The application throttling policy is always Unlimited. Rate limits are
    enforced by the subscription tier; set it with --api-tier.
  * Legacy application-bound keys are deprecated and disabled by default in 4.7.
  * DCR registers a new OAuth client per run; prefer --token for idempotent reruns.

EOF
}

# ------------------------------------------------------------------------------
# Environment File (.env)
# ------------------------------------------------------------------------------
# Pre-scan for --env-file so the file is loaded before flag parsing.
preparse_env_file() {
    local -a args=("$@")
    local i
    for ((i = 0; i < ${#args[@]}; i++)); do
        if [ "${args[$i]}" = "--env-file" ] && [ $((i + 1)) -lt "${#args[@]}" ]; then
            ENV_FILE="${args[$((i + 1))]}"
        fi
    done
}

# Loads the .env file. Values already present in the environment are restored
# after sourcing, so the effective precedence is: CLI > environment > .env.
load_env_file() {
    if [ ! -f "$ENV_FILE" ]; then
        return 1
    fi

    local -A _prev_values=()
    local _key
    for _key in APIM_BASE_URL WSO2_BASE_URL BASE_URL \
                APIM_USERNAME WSO2_USERNAME WSO2_USER \
                APIM_PASSWORD WSO2_PASSWORD \
                APIM_TOKEN WSO2_TOKEN; do
        if [ -n "${!_key:-}" ]; then
            _prev_values["$_key"]="${!_key}"
        fi
    done

    # shellcheck disable=SC1090
    set -a
    . "$ENV_FILE"
    set +a

    for _key in "${!_prev_values[@]}"; do
        export "$_key=${_prev_values[$_key]}"
    done

    ENV_LOADED="true"
    return 0
}

# Maps .env keys onto internal variables without overriding anything already set
# by the environment or by CLI flags (call again after parse_args).
apply_env_defaults() {
    if [ -z "$BASE_URL" ]; then
        BASE_URL="${APIM_BASE_URL:-${WSO2_BASE_URL:-}}"
    fi
    BASE_URL="${BASE_URL%/}"
    if [ -z "$WSO2_USER" ]; then
        WSO2_USER="${APIM_USERNAME:-${WSO2_USERNAME:-}}"
    fi
    if [ -z "$WSO2_PASSWORD" ]; then
        WSO2_PASSWORD="${APIM_PASSWORD:-}"
    fi
    if [ -z "$ACCESS_TOKEN" ]; then
        ACCESS_TOKEN="${APIM_TOKEN:-${WSO2_TOKEN:-}}"
    fi
}

# ------------------------------------------------------------------------------
# Argument Parsing
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -b|--base-url)        BASE_URL="${2%/}"; shift 2 ;;
            -e|--env)             ENV_LABEL="$2"; shift 2 ;;
            --token)              ACCESS_TOKEN="$2"; shift 2 ;;
            -u|--user)            WSO2_USER="$2"; shift 2 ;;
            -p|--password)        WSO2_PASSWORD="$2"; shift 2 ;;
            --secure)             INSECURE="false"; shift ;;
            --env-file)           ENV_FILE="$2"; shift 2 ;;
            -a|--app)             APP_NAME="$2"; shift 2 ;;
            --app-description)    APP_DESCRIPTION="$2"; shift 2 ;;
            --token-type)         APP_TOKEN_TYPE="$2"; shift 2 ;;
            --api)                API_SPECS+=("$2"); shift 2 ;;
            --api-tier)           SUB_TIER="$2"; shift 2 ;;
            --skip-subscription)  SKIP_SUBSCRIPTION="true"; shift ;;
            --key-name)           KEY_NAME="$2"; shift 2 ;;
            --key-type)           KEY_TYPE="$2"; shift 2 ;;
            --validity)           KEY_VALIDITY="$2"; shift 2 ;;
            --rotate)             ROTATE_KEY="true"; shift ;;
            --skip-association)   SKIP_ASSOCIATION="true"; shift ;;
            --dry-run)            DRY_RUN="true"; shift ;;
            -y|--yes)             NON_INTERACTIVE="true"; shift ;;
            --verbose)            VERBOSE="true"; shift ;;
            -h|--help)            show_help; exit 0 ;;
            *)
                log failure "Unknown parameter: $1"
                echo "Use --help for usage instructions."
                exit 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Validation
# ------------------------------------------------------------------------------
check_tools() {
    log progress "Verifying required tools"
    local -a required_bins=("curl" "jq")
    for bin in "${required_bins[@]}"; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            log failure "Missing required utility: $bin. Please install it."
            exit 1
        fi
    done
    log success "Tools verified: curl, jq"
}

validate_config() {
    if [ -z "$APP_NAME" ]; then
        log failure "--app is required."
        exit 1
    fi
    if [ "${#API_SPECS[@]}" -eq 0 ] && [ "$SKIP_SUBSCRIPTION" = "true" ]; then
        log warn "No --api given; only the application will be provisioned."
    fi
    for spec in "${API_SPECS[@]}"; do
        if [[ "$spec" != *:* ]]; then
            log failure "Invalid --api value '$spec'. Expected <name:version>."
            exit 1
        fi
    done
    if [ -z "$KEY_NAME" ]; then
        KEY_NAME="$APP_NAME"
    fi
    case "$KEY_TYPE" in
        PRODUCTION|SANDBOX) ;;
        *) log failure "--key-type must be PRODUCTION or SANDBOX."; exit 1 ;;
    esac
    case "$APP_TOKEN_TYPE" in
        OAUTH|JWT) ;;
        *) log failure "--token-type must be OAUTH or JWT."; exit 1 ;;
    esac
    if [ -n "$KEY_VALIDITY" ] && ! [[ "$KEY_VALIDITY" =~ ^[0-9]+$ ]]; then
        log failure "--validity must be a number of seconds."
        exit 1
    fi
    [ "$INSECURE" = "true" ] && CURL_TLS=(-k) || CURL_TLS=()
}

# ------------------------------------------------------------------------------
# HTTP helpers
# ------------------------------------------------------------------------------
# do_request <method> <path> [json-body]
# Uses ACCESS_TOKEN. Sets RESP_CODE and RESP_BODY.
do_request() {
    local method="$1"
    local path="$2"
    local body="${3:-}"

    local -a cmd=(curl "${CURL_TLS[@]}" -sS -m 45 -X "$method" "${BASE_URL}${path}"
        -H "Authorization: Bearer ${ACCESS_TOKEN}"
        -H "Accept: application/json"
        -w '\n%{http_code}')

    if [ -n "$body" ]; then
        cmd+=(-H "Content-Type: application/json" -d "$body")
    fi

    if [ "$VERBOSE" = "true" ]; then
        log info "HTTP ${method} ${path}"
        [ -n "$body" ] && echo "  body: ${body}"
    fi

    local out
    if ! out=$("${cmd[@]}" 2>&1); then
        RESP_CODE="000"
        RESP_BODY="$out"
        return 1
    fi

    RESP_CODE=$(printf '%s' "$out" | tail -n1)
    RESP_BODY=$(printf '%s' "$out" | sed '$d')

    if [ "$VERBOSE" = "true" ]; then
        echo "  status: ${RESP_CODE}"
        echo "  response: $(printf '%s' "$RESP_BODY" | head -c 500)"
    fi
    return 0
}

# Anonymous GET (used for API discovery only; /apis is public)
do_public_request() {
    local path="$1"
    local -a cmd=(curl "${CURL_TLS[@]}" -sS -m 30 "${BASE_URL}${path}"
        -H "Accept: application/json"
        -w '\n%{http_code}')
    local out
    out=$("${cmd[@]}" 2>&1) || { RESP_CODE="000"; RESP_BODY="$out"; return 1; }
    RESP_CODE=$(printf '%s' "$out" | tail -n1)
    RESP_BODY=$(printf '%s' "$out" | sed '$d')
    return 0
}

urlencode() {
    jq -rn --arg s "$1" '$s|@uri'
}

# jq_list [jq-options] <filter>
# Applies <filter> to a normalized list (accepts array or {list: [...]}).
jq_list() {
    local filter="${!#}"
    local -a opts=("${@:1:$(( $# - 1 ))}")
    jq "${opts[@]}" "${LIST_PREFIX} | ${filter}"
}

# ------------------------------------------------------------------------------
# Authentication
# ------------------------------------------------------------------------------
ensure_base_url() {
    [ -n "$BASE_URL" ] && return 0
    if [ "$NON_INTERACTIVE" = "true" ]; then
        log failure "No base URL found. Pass --base-url or set APIM_BASE_URL in ${ENV_FILE}."
        return 1
    fi
    read -rp "Control plane base URL: " BASE_URL
    BASE_URL="${BASE_URL%/}"
    if [ -z "$BASE_URL" ]; then
        log failure "Base URL is required."
        return 1
    fi
    return 0
}

# Prompts only for values that could not be loaded from CLI/env/.env.
prompt_credentials() {
    if [ -z "$WSO2_USER" ]; then
        if [ "$NON_INTERACTIVE" = "true" ]; then
            log failure "No username found. Pass --user or set APIM_USERNAME in ${ENV_FILE}."
            return 1
        fi
        read -rp "Portal username: " WSO2_USER
    fi
    if [ -z "$WSO2_PASSWORD" ]; then
        if [ "$NON_INTERACTIVE" = "true" ]; then
            log failure "No password found. Pass --password or set APIM_PASSWORD in ${ENV_FILE}."
            return 1
        fi
        read -rsp "Portal password: " WSO2_PASSWORD
        echo ""
    fi
    return 0
}

# Step 1: Dynamic Client Registration (RFC 7591) -> clientId/clientSecret
dcr_register() {
    log progress "Registering OAuth client via DCR (v0.17)"
    local payload
    payload=$(jq -n \
        --arg owner "$WSO2_USER" \
        --arg name "rest-provisioner-${APP_NAME}" \
        '{callbackUrl:"http://localhost", clientName:$name, owner:$owner,
          grantType:"password refresh_token client_credentials", saasApp:true}')

    local out
    out=$(curl "${CURL_TLS[@]}" -sS -m 45 -X POST "${BASE_URL}/client-registration/v0.17/register" \
        -u "${WSO2_USER}:${WSO2_PASSWORD}" \
        -H "Content-Type: application/json" \
        -d "$payload" -w '\n%{http_code}' 2>&1) || {
        log failure "DCR request failed (network error)."
        return 1
    }

    local code body
    code=$(printf '%s' "$out" | tail -n1)
    body=$(printf '%s' "$out" | sed '$d')

    if [ "$code" != "200" ] && [ "$code" != "201" ]; then
        log failure "DCR failed (HTTP ${code}): $(printf '%s' "$body" | head -c 300)"
        return 1
    fi

    DCR_CLIENT_ID=$(printf '%s' "$body" | jq -r '.clientId // empty')
    DCR_CLIENT_SECRET=$(printf '%s' "$body" | jq -r '.clientSecret // empty')
    if [ -z "$DCR_CLIENT_ID" ] || [ -z "$DCR_CLIENT_SECRET" ]; then
        log failure "DCR response missing clientId/clientSecret."
        return 1
    fi
    log success "DCR client registered: ${DCR_CLIENT_ID:0:12}…"
}

# Step 2: password grant token with the scopes this script needs
fetch_token() {
    log progress "Requesting access token (password grant)"
    local scope="apim:subscribe apim:app_manage apim:sub_manage apim:api_key"
    local out
    out=$(curl "${CURL_TLS[@]}" -sS -m 45 -X POST "${BASE_URL}/oauth2/token" \
        -u "${DCR_CLIENT_ID}:${DCR_CLIENT_SECRET}" \
        -d "grant_type=password" \
        --data-urlencode "username=${WSO2_USER}" \
        --data-urlencode "password=${WSO2_PASSWORD}" \
        --data-urlencode "scope=${scope}" -w '\n%{http_code}' 2>&1) || {
        log failure "Token request failed (network error)."
        return 1
    }

    local code body
    code=$(printf '%s' "$out" | tail -n1)
    body=$(printf '%s' "$out" | sed '$d')
    if [ "$code" != "200" ]; then
        log failure "Token request failed (HTTP ${code}): $(printf '%s' "$body" | head -c 300)"
        return 1
    fi

    ACCESS_TOKEN=$(printf '%s' "$body" | jq -r '.access_token // empty')
    if [ -z "$ACCESS_TOKEN" ]; then
        log failure "Token response did not contain access_token."
        return 1
    fi
    log success "Access token acquired."
}

authenticate() {
    if [ -n "$ACCESS_TOKEN" ]; then
        log info "Using supplied bearer token."
        return 0
    fi
    prompt_credentials || return 1
    dcr_register || return 1
    fetch_token || return 1
}

# ------------------------------------------------------------------------------
# Application
# ------------------------------------------------------------------------------
# Resolves APP_ID, creating the application when missing.
resolve_application() {
    log progress "Resolving application '${APP_NAME}'"
    local q
    q=$(urlencode "$APP_NAME")
    do_request GET "/api/am/devportal/v3/applications?query=${q}&limit=100"

    if [ "$RESP_CODE" != "200" ]; then
        log failure "Application lookup failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 300)"
        return 1
    fi

    APP_ID=$(printf '%s' "$RESP_BODY" | jq_list -r --arg n "$APP_NAME" \
        'map(select((((.name // "") | ascii_downcase)) == ($n | ascii_downcase))) | .[0].applicationId // empty')

    if [ -n "$APP_ID" ]; then
        log success "Reusing existing application: ${APP_ID}"
        APP_CREATED="false"
        return 0
    fi

    log progress "Application not found, creating it"
    local payload
    payload=$(jq -n \
        --arg name "$APP_NAME" \
        --arg tier "$APP_TIER" \
        --arg desc "$APP_DESCRIPTION" \
        --arg tt "$APP_TOKEN_TYPE" \
        '{name:$name, throttlingPolicy:$tier,
          description:(if $desc == "" then null else $desc end),
          tokenType:$tt}')

    do_request POST "/api/am/devportal/v3/applications" "$payload"
    case "$RESP_CODE" in
        201)
            APP_ID=$(printf '%s' "$RESP_BODY" | jq -r '.applicationId // empty')
            APP_CREATED="true"
            log success "Application created: ${APP_ID}"
            ;;
        202)
            log warn "Application creation is pending a workflow (HTTP 202)."
            log warn "Approve it via the Admin API (GET /api/am/admin/v4/workflows) and re-run."
            return 1
            ;;
        *)
            log failure "Application creation failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 400)"
            return 1
            ;;
    esac

    if [ -z "$APP_ID" ]; then
        log failure "Application response did not contain applicationId."
        return 1
    fi
}

# ------------------------------------------------------------------------------
# API resolution
# ------------------------------------------------------------------------------
# resolve_api <name> <version> -> API_ID, API_CONTEXT
resolve_api() {
    local name="$1"
    local version="$2"
    local q
    # Search by name only, then filter on exact name+version client-side.
    q=$(urlencode "name:${name}")
    # Role-based visibility hides some APIs from anonymous search, so prefer
    # the authenticated endpoint whenever a token is available.
    if [ -n "$ACCESS_TOKEN" ]; then
        do_request GET "/api/am/devportal/v3/apis?query=${q}&limit=100" || true
    else
        do_public_request "/api/am/devportal/v3/apis?query=${q}&limit=100"
    fi

    if [ "$RESP_CODE" != "200" ]; then
        log failure "API search failed for '${name}:${version}' (HTTP ${RESP_CODE})"
        return 1
    fi

    local match
    match=$(printf '%s' "$RESP_BODY" | jq_list -c --arg n "$name" --arg v "$version" \
        'map(select(.name == $n and .version == $v)) | .[0] // empty')

    if [ -z "$match" ] || [ "$match" = "null" ]; then
        log failure "API '${name}:${version}' not found in the Developer Portal."
        return 1
    fi

    API_ID=$(printf '%s' "$match" | jq -r '.id // empty')
    API_CONTEXT=$(printf '%s' "$match" | jq -r '.context // empty')
    API_STATUS=$(printf '%s' "$match" | jq -r '.lifeCycleStatus // empty' 2>/dev/null || true)
    [ -z "$API_STATUS" ] && API_STATUS="UNKNOWN"

    if [ "$API_STATUS" != "PUBLISHED" ] && [ "$API_STATUS" != "PROTOTYPED" ]; then
        log warn "API '${name}:${version}' lifecycle is '${API_STATUS}' (not PUBLISHED). Subscription may fail."
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Subscription
# ------------------------------------------------------------------------------
# ensure_subscription -> sets SUB_RESULT (CREATED|EXISTS|SKIPPED|PENDING|FAILED)
ensure_subscription() {
    SUB_RESULT="SKIPPED"
    [ "$SKIP_SUBSCRIPTION" = "true" ] && return 0

    do_request GET "/api/am/devportal/v3/subscriptions?applicationId=${APP_ID}&apiId=${API_ID}&limit=10"
    if [ "$RESP_CODE" != "200" ]; then
        log failure "Subscription lookup failed (HTTP ${RESP_CODE})"
        SUB_RESULT="FAILED"
        return 1
    fi

    local existing
    existing=$(printf '%s' "$RESP_BODY" | jq_list -r 'length // 0')
    if [ "${existing:-0}" -gt 0 ]; then
        log info "Subscription already exists."
        SUB_RESULT="EXISTS"
        return 0
    fi

    local payload
    payload=$(jq -n --arg app "$APP_ID" --arg api "$API_ID" --arg tier "$SUB_TIER" \
        '{applicationId:$app, apiId:$api, throttlingPolicy:$tier}')

    do_request POST "/api/am/devportal/v3/subscriptions" "$payload"
    case "$RESP_CODE" in
        201) SUB_RESULT="CREATED"; log success "Subscribed with tier '${SUB_TIER}'." ;;
        202) SUB_RESULT="PENDING"; log warn "Subscription pending workflow approval (HTTP 202)." ;;
        400)
            SUB_RESULT="FAILED"
            log failure "Subscription rejected (HTTP 400): $(printf '%s' "$RESP_BODY" | head -c 300)"
            log warn "Check that tier '${SUB_TIER}' is offered: GET /apis/${API_ID}/subscription-policies"
            return 1
            ;;
        *)
            SUB_RESULT="FAILED"
            log failure "Subscription failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 300)"
            return 1
            ;;
    esac
    return 0
}

# ------------------------------------------------------------------------------
# API key generation
# ------------------------------------------------------------------------------
# ensure_api_key -> sets KEY_RESULT (CREATED|ROTATED|EXISTS|FAILED) and KEY_VALUE
ensure_api_key() {
    KEY_VALUE=""
    KEY_UUID=""

    do_request GET "/api/am/devportal/v3/apis/${API_ID}/api-keys"
    if [ "$RESP_CODE" = "404" ]; then
        RESP_BODY="[]"
    elif [ "$RESP_CODE" != "200" ]; then
        log failure "API key lookup failed (HTTP ${RESP_CODE})"
        KEY_RESULT="FAILED"
        return 1
    fi

    local existing
    existing=$(printf '%s' "$RESP_BODY" | jq_list -c --arg k "$KEY_NAME" \
        'map(select(((.keyName // .name // "") == $k))) | .[0] // empty')

    if [ -n "$existing" ] && [ "$existing" != "null" ]; then
        KEY_UUID=$(printf '%s' "$existing" | jq -r '.keyUUID // .keyId // .uuid // empty')
        if [ "$ROTATE_KEY" = "true" ]; then
            log progress "Rotating existing key '${KEY_NAME}'"
            local payload
            payload=$(jq -n --arg k "$KEY_UUID" '{keyUUID:$k}')
            do_request POST "/api/am/devportal/v3/apis/${API_ID}/api-keys/regenerate" "$payload"
            if [ "$RESP_CODE" != "200" ]; then
                log failure "Key rotation failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 300)"
                KEY_RESULT="FAILED"
                return 1
            fi
            KEY_VALUE=$(printf '%s' "$RESP_BODY" | jq -r '.apikey // empty')
            KEY_RESULT="ROTATED"
            log success "Key rotated (association preserved)."
            return 0
        fi
        log info "Key '${KEY_NAME}' already exists; leaving it untouched (use --rotate to rotate)."
        KEY_RESULT="EXISTS"
        return 0
    fi

    local payload
    payload=$(jq -n --arg k "$KEY_NAME" --arg t "$KEY_TYPE" --arg v "$KEY_VALIDITY" \
        '{keyName:$k, keyType:$t}
         + (if $v == "" then {} else {validityPeriod:($v|tonumber)} end)')

    do_request POST "/api/am/devportal/v3/apis/${API_ID}/api-keys/generate" "$payload"
    if [ "$RESP_CODE" != "200" ]; then
        log failure "Key generation failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 300)"
        KEY_RESULT="FAILED"
        return 1
    fi

    KEY_VALUE=$(printf '%s' "$RESP_BODY" | jq -r '.apikey // empty')
    KEY_RESULT="CREATED"
    log success "API key generated (${KEY_TYPE})."

    # Some builds return the key id on generate; otherwise re-list the API keys.
    KEY_UUID=$(printf '%s' "$RESP_BODY" | jq -r '.keyUUID // .keyId // .uuid // empty' 2>/dev/null || true)

    if [ -z "$KEY_UUID" ]; then
        do_request GET "/api/am/devportal/v3/apis/${API_ID}/api-keys"
        KEY_UUID=$(printf '%s' "$RESP_BODY" | jq_list -r --arg k "$KEY_NAME" \
            'map(select(((.keyName // .name // "") == $k))) | .[0] | (.keyUUID // .keyId // .uuid // empty)' 2>/dev/null || true)
    fi

    # Last resort: a single stored key can only be the one just created.
    if [ -z "$KEY_UUID" ]; then
        KEY_UUID=$(printf '%s' "$RESP_BODY" | jq_list -r \
            'if length == 1 then (.[0] | (.keyUUID // .keyId // .uuid // empty)) else empty end' 2>/dev/null || true)
    fi

    if [ -z "$KEY_UUID" ]; then
        log warn "Could not resolve keyUUID for '${KEY_NAME}'. Association will be skipped."
        if [ "$VERBOSE" = "true" ]; then
            log info "api-keys response: $(printf '%s' "$RESP_BODY" | head -c 400)"
        fi
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Association
# ------------------------------------------------------------------------------
# APIM 4.7 reports the sentinel "NO_ASSOCIATION" when a key has no application.
is_associated_app() {
    local value="$1"
    [ -z "$value" ] && return 1
    case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in
        null|none|no_association|noassociation) return 1 ;;
    esac
    return 0
}

# ensure_association -> sets ASSOC_RESULT (CREATED|EXISTS|SKIPPED|FAILED)
ensure_association() {
    ASSOC_RESULT="SKIPPED"
    if [ "$SKIP_ASSOCIATION" = "true" ]; then
        return 0
    fi
    if [ -z "$KEY_UUID" ]; then
        log warn "No keyUUID available; cannot associate."
        ASSOC_RESULT="FAILED"
        return 1
    fi

    # api-keys list exposes associatedApp for each key
    do_request GET "/api/am/devportal/v3/apis/${API_ID}/api-keys"
    local associated
    associated=$(printf '%s' "$RESP_BODY" | jq_list -r --arg k "$KEY_UUID" \
        'map(select(((.keyUUID // .keyId // .uuid // "") == $k)))
         | .[0] | (.associatedApp // .associatedApplication // .applicationName // empty)' 2>/dev/null || true)

    if is_associated_app "$associated"; then
        log info "Key already associated with '${associated}'."
        ASSOC_RESULT="EXISTS"
        return 0
    fi

    local payload
    payload=$(jq -n --arg k "$KEY_UUID" --arg a "$APP_ID" \
        '{keyUUID:$k, applicationUUID:$a}')

    do_request POST "/api/am/devportal/v3/apis/${API_ID}/api-keys/associate" "$payload"
    if [ "$RESP_CODE" != "200" ]; then
        log failure "Association failed (HTTP ${RESP_CODE}): $(printf '%s' "$RESP_BODY" | head -c 300)"
        ASSOC_RESULT="FAILED"
        return 1
    fi

    ASSOC_RESULT="CREATED"
    log success "Key associated with application."
    return 0
}

# ------------------------------------------------------------------------------
# Audit
# ------------------------------------------------------------------------------
csv_escape() {
    printf '%s' "$1" | sed 's/"/""/g'
}

write_audit_header() {
    AUDIT_CSV="${OUTPUT_DIR}/wso2_app_key_provision_${AUDIT_STAMP}.csv"
    mkdir -p "$OUTPUT_DIR"
    echo "Index,Environment,API,Version,ApiId,Application,ApplicationId,Subscription,KeyName,KeyType,Association,Status,Message" > "$AUDIT_CSV"
}

write_audit_row() {
    local idx="$1" api="$2" ver="$3" api_id="$4"
    local sub="$5" assoc="$6" status="$7" msg="$8"
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
        "$idx" "$(csv_escape "$ENV_LABEL")" "$(csv_escape "$api")" "$(csv_escape "$ver")" \
        "$api_id" "$(csv_escape "$APP_NAME")" "$APP_ID" "$sub" \
        "$(csv_escape "$KEY_NAME")" "$KEY_TYPE" "$assoc" "$status" "$(csv_escape "$msg")" >> "$AUDIT_CSV"
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    preparse_env_file "$@"
    if load_env_file; then
        log info "Loaded connection settings from ${ENV_FILE}"
    else
        log info "No .env found at ${ENV_FILE}; using environment/CLI values"
    fi
    apply_env_defaults

    parse_args "$@"
    apply_env_defaults   # CLI flags already applied; only fills remaining gaps

    echo ""
    log header "============================================================"
    log header "⚓ WSO2 Application / Subscription / API Key Provisioner ⚓"
    log header "============================================================"

    check_tools
    validate_config
    ensure_base_url || exit 1

    log header "--- Provisioning Plan ---"
    echo -e "  ${BOLD}Base URL${WHITE}       : ${CYAN}${BASE_URL}${WHITE}"
    [ -n "$ENV_LABEL" ] && echo -e "  ${BOLD}Environment${WHITE}      : ${CYAN}${ENV_LABEL}${WHITE}"
    echo -e "  ${BOLD}Application${WHITE}      : ${CYAN}${APP_NAME}${WHITE} (tier: ${APP_TIER}, token: ${APP_TOKEN_TYPE})"
    if [ "${#API_SPECS[@]}" -gt 0 ]; then
        echo -e "  ${BOLD}APIs${WHITE}             : ${API_SPECS[*]}"
        [ "$SKIP_SUBSCRIPTION" = "true" ] && echo -e "  ${BOLD}Subscriptions${WHITE}    : ${YELLOW}skipped${WHITE}" \
                                          || echo -e "  ${BOLD}Subscriptions${WHITE}    : tier ${SUB_TIER}"
    fi
    echo -e "  ${BOLD}API Keys${WHITE}         : name ${KEY_NAME}, type ${KEY_TYPE}${KEY_VALIDITY:+, validity ${KEY_VALIDITY}s}"
    [ "$ROTATE_KEY" = "true" ] && echo -e "  ${BOLD}Rotation${WHITE}         : enabled"
    [ "$SKIP_ASSOCIATION" = "true" ] && echo -e "  ${BOLD}Association${WHITE}      : ${YELLOW}skipped${WHITE}"
    echo -e "  ${BOLD}Dry-Run${WHITE}          : ${DRY_RUN}"
    echo ""

    if [ "$DRY_RUN" = "true" ]; then
        log info "[DRY-RUN] Would create/reuse application '${APP_NAME}'"
        local i=1
        for spec in "${API_SPECS[@]}"; do
            local n="${spec%%:*}" v="${spec#*:}"
            log info "[DRY-RUN] [${i}] Would resolve API '${n}:${v}', subscribe (tier ${SUB_TIER}), generate key '${KEY_NAME}' (${KEY_TYPE}) and associate"
            ((i++))
        done
        log info "[DRY-RUN] No network calls performed."
        exit 0
    fi

    if [ "$NON_INTERACTIVE" != "true" ]; then
        local confirm
        read -rp "Proceed with provisioning? [Y/n]: " confirm
        confirm="${confirm:-Y}"
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            log info "Aborted by user."
            exit 0
        fi
    fi

    authenticate || exit 1
    resolve_application || exit 1

    AUDIT_STAMP=$(date +"%Y%m%d_%H%M%S_%3N")
    write_audit_header

    echo ""
    log header "============================================================"
    log header "🚀 Provisioning APIs..."
    log header "============================================================"

    [ "${#API_SPECS[@]}" -eq 0 ] && log info "No APIs requested; application-only run complete."

    local idx=0
    for spec in "${API_SPECS[@]}"; do
        ((idx++))
        ((COUNT_APIS++))

        local api_name="${spec%%:*}"
        local api_ver="${spec#*:}"
        API_ID=""
        API_CONTEXT=""
        KEY_UUID=""
        SUB_RESULT="SKIPPED"
        ASSOC_RESULT="SKIPPED"
        KEY_RESULT="SKIPPED"
        local row_status="SUCCESS"
        local row_msg=""

        echo ""
        log progress "[${idx}/${#API_SPECS[@]}] ${api_name}:${api_ver}"

        if ! resolve_api "$api_name" "$api_ver"; then
            ((COUNT_FAILED++))
            write_audit_row "$idx" "$api_name" "$api_ver" "" "SKIPPED" "SKIPPED" "FAILED" "API not found"
            continue
        fi
        log info "API ID: ${API_ID} (context: ${API_CONTEXT})"

        if ! ensure_subscription; then
            row_status="FAILED"
            row_msg="subscription: ${SUB_RESULT}"
        fi

        if [ "$SUB_RESULT" = "PENDING" ]; then
            row_status="PENDING"
            row_msg="subscription pending workflow approval"
            ((COUNT_FAILED++))
            write_audit_row "$idx" "$api_name" "$api_ver" "$API_ID" "$SUB_RESULT" "SKIPPED" "$row_status" "$row_msg"
            continue
        fi

        if ! ensure_api_key; then
            row_status="FAILED"
            row_msg="${row_msg:+$row_msg; }key: ${KEY_RESULT}"
            ((COUNT_FAILED++))
            write_audit_row "$idx" "$api_name" "$api_ver" "$API_ID" "$SUB_RESULT" "SKIPPED" "$row_status" "$row_msg"
            continue
        fi

        if [ -z "$KEY_VALUE" ]; then
            echo -e "  ${YELLOW}[${api_name}:${api_ver}] key '${KEY_NAME}' already exists; value not retrievable${WHITE}"
        fi
        SUMMARY_KEYS+=("${api_name}:${api_ver}|${KEY_NAME}|${KEY_VALUE}")

        if ! ensure_association; then
            row_status="FAILED"
            row_msg="${row_msg:+$row_msg; }association: ${ASSOC_RESULT}"
        fi

        if [ "$row_status" = "SUCCESS" ]; then
            ((COUNT_OK++))
        else
            ((COUNT_FAILED++))
        fi

        write_audit_row "$idx" "$api_name" "$api_ver" "$API_ID" "$SUB_RESULT" "$ASSOC_RESULT" "$row_status" "$row_msg"
    done

    # Copy audit log
    if [ -d "$AGENT_OUT_DIR" ] && [ -f "$AUDIT_CSV" ]; then
        cp -f "$AUDIT_CSV" "${AGENT_OUT_DIR}/" 2>/dev/null || true
    fi

    echo ""
    log header "============================================================"
    log header "📊 Provisioning Summary"
    log header "============================================================"
    echo -e "  Application        : ${BOLD}${APP_NAME}${WHITE} (${APP_ID})"
    echo -e "  APIs Processed     : ${BOLD}${COUNT_APIS}${WHITE}"
    echo -e "  Successful         : ${GREEN}${COUNT_OK}${WHITE}"
    echo -e "  Failed / Pending    : ${RED}${COUNT_FAILED}${WHITE}"
    if [ "${#SUMMARY_KEYS[@]}" -gt 0 ]; then
        echo -e "  ${BOLD}API Keys${WHITE}"
        local entry entry_api entry_name entry_value
        for entry in "${SUMMARY_KEYS[@]}"; do
            entry_api="${entry%%|*}"
            entry_name="${entry#*|}"
            entry_name="${entry_name%%|*}"
            entry_value="${entry#*|*|}"
            if [ -n "$entry_value" ]; then
                echo -e "    - ${entry_api} [${entry_name}] : ${BOLD}${YELLOW}${entry_value}${WHITE}"
            else
                echo -e "    - ${entry_api} [${entry_name}] : ${YELLOW}(existing key; value not retrievable, use --rotate)${WHITE}"
            fi
        done
    fi
    echo -e "  Audit Log          : ${BOLD}${AUDIT_CSV}${WHITE}"
    log header "============================================================"

    [ "$COUNT_FAILED" -gt 0 ] && exit 1 || exit 0
}

main "$@"