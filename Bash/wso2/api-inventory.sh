#!/usr/bin/env bash

# Combined WSO2 API inventory report.
# Merges check-deployed-apis.sh and get_api_security_scheme.sh, and adds
# resource paths, HTTP methods, and backend endpoint URLs.
#
# Output columns:
#   Publisher URL, API Name, Resource Path, Method, Backend URL,
#   Security Scheme, External/Internal, Deployed Environments,
#   Subscribed Applications

# --- Configuration ---

# Gateway environments considered "external".
# An API deployed to any of these environments is marked "External";
# otherwise it is marked "Internal".
EXTERNAL_ENVIRONMENTS=("apim-gw-v4-ext" "new-nga-apigwc" "External")

# Output CSV path (override with the first argument or OUTPUT_CSV env var)
OUTPUT_CSV="${1:-${OUTPUT_CSV:-api_inventory.csv}}"

# Script directory so .env can be found regardless of the CWD
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load environment variables (username / password / base URL)
if [ -f "${SCRIPT_DIR}/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/.env"
    set +a
else
    echo "Error: .env file not found at ${SCRIPT_DIR}/.env!" >&2
    exit 1
fi

# APIM Base URL (from .env, overridable via environment)
if [ -z "${APIM_BASE_URL}" ]; then
    read -p "Enter APIM Base URL [https://apim-dev.example.com]: " INPUT_URL
    APIM_BASE_URL=${INPUT_URL:-https://apim-dev.example.com}
fi

# Prefer basic auth from .env. Use tokens only when AUTH_MODE=tokens,
# or when username/password are not provided and .env.tokens is available.
USE_TOKENS=false
if [ "${AUTH_MODE:-}" == "tokens" ]; then
    if [ -f "${SCRIPT_DIR}/.env.tokens" ]; then
        set -a
        # shellcheck disable=SC1091
        source "${SCRIPT_DIR}/.env.tokens"
        set +a
    fi
    USE_TOKENS=true
elif [ -z "${APIM_USERNAME}" ] || [ -z "${APIM_PASSWORD}" ]; then
    if [ -f "${SCRIPT_DIR}/.env.tokens" ]; then
        set -a
        # shellcheck disable=SC1091
        source "${SCRIPT_DIR}/.env.tokens"
        set +a
        USE_TOKENS=true
    fi
fi

check_and_ask_credentials() {
    if [ "$USE_TOKENS" = true ]; then
        if [ -z "${AM_ACC_TOKEN_DEFAULT_P2}" ]; then
            read -p "Enter AM_ACC_TOKEN_DEFAULT_P2 (Cookie): " AM_ACC_TOKEN_DEFAULT_P2
        fi
        if [ -z "${WSO2_AM_TOKEN_1_Default}" ]; then
            read -p "Enter WSO2_AM_TOKEN_1_Default (Bearer Token): " WSO2_AM_TOKEN_1_Default
        fi
    else
        if [ -z "${APIM_USERNAME}" ]; then
            read -p "Enter APIM username: " APIM_USERNAME
        fi
        if [ -z "${APIM_PASSWORD}" ]; then
            read -s -p "Enter APIM password: " APIM_PASSWORD
            echo
        fi
    fi
}

check_and_ask_credentials

if [ "$USE_TOKENS" = true ]; then
    echo "Auth mode: cookie/bearer tokens"
else
    echo "Auth mode: basic auth (APIM_USERNAME/APIM_PASSWORD)"
fi

PUBLISHER_API="${APIM_BASE_URL}/api/am/publisher/v3"

# Fetch a publisher REST API resource using the configured auth method.
# Retries once with fresh credentials on 401/403.
publisher_api_get() {
    local PATH_AND_QUERY="$1"
    local RESPONSE HTTP_CODE BODY

    fetch_once() {
        if [ "$USE_TOKENS" = true ]; then
            curl -s -w "\n%{http_code}" "${PUBLISHER_API}${PATH_AND_QUERY}" \
                -b "AM_ACC_TOKEN_DEFAULT_P2=${AM_ACC_TOKEN_DEFAULT_P2}" \
                -H "accept: application/json" \
                -H "authorization: Bearer ${WSO2_AM_TOKEN_1_Default}"
        else
            curl -s -w "\n%{http_code}" "${PUBLISHER_API}${PATH_AND_QUERY}" \
                -u "${APIM_USERNAME}:${APIM_PASSWORD}" \
                -H "accept: application/json"
        fi
    }

    RESPONSE=$(fetch_once)
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$ d')

    if [ "$HTTP_CODE" == "401" ] || [ "$HTTP_CODE" == "403" ]; then
        echo "Authorization failed (HTTP $HTTP_CODE). Re-checking credentials..." >&2
        if [ "$USE_TOKENS" = true ]; then
            AM_ACC_TOKEN_DEFAULT_P2=""
            WSO2_AM_TOKEN_1_Default=""
        else
            APIM_USERNAME=""
            APIM_PASSWORD=""
        fi
        check_and_ask_credentials

        RESPONSE=$(fetch_once)
        HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
        BODY=$(echo "$RESPONSE" | sed '$ d')

        if [ "$HTTP_CODE" == "401" ] || [ "$HTTP_CODE" == "403" ]; then
            echo "Error: Authorization failed again (HTTP $HTTP_CODE)." >&2
            echo "$BODY" >&2
            return 1
        fi
    fi

    echo "$BODY"
}

contains_element() {
    local e match="$1"
    shift
    for e; do
        [[ "$e" == "$match" ]] && return 0
    done
    return 1
}

# Fetch all APIs with pagination
echo "Fetching all APIs from ${APIM_BASE_URL}..."
APIS_LIST="[]"
OFFSET=0
LIMIT=100
while :; do
    PAGE_JSON=$(publisher_api_get "/apis?limit=${LIMIT}&offset=${OFFSET}" || true)
    if ! echo "${PAGE_JSON}" | jq -e '.list' >/dev/null 2>&1; then
        echo "Error: Failed to fetch API list. Response:" >&2
        echo "${PAGE_JSON}" >&2
        exit 1
    fi

    APIS_LIST=$(printf '%s\n%s\n' "$APIS_LIST" "$PAGE_JSON" | jq -s '.[0] + .[1].list')

    PAGE_COUNT=$(echo "${PAGE_JSON}" | jq '.list | length')
    TOTAL=$(echo "${PAGE_JSON}" | jq '.pagination.total // 0')
    OFFSET=$((OFFSET + PAGE_COUNT))

    if [ "$PAGE_COUNT" -eq 0 ] || [ "$OFFSET" -ge "$TOTAL" ]; then
        break
    fi
done

TOTAL_APIS=$(echo "${APIS_LIST}" | jq 'length')
echo "Processing ${TOTAL_APIS} APIs..."

# Emit CSV header
echo '"Publisher URL","API Name","Resource Path","Method","Backend URL","Security Scheme","External/Internal","Deployed Environments","Subscribed Applications"' > "${OUTPUT_CSV}"

CURRENT=0
while IFS= read -r api; do
    if [ -z "$api" ]; then
        continue
    fi
    ((CURRENT++))
    API_ID=$(echo "$api" | jq -r '.id')
    API_NAME=$(echo "$api" | jq -r '.name')
    API_VER=$(echo "$api" | jq -r '.version')

    echo "[$CURRENT/$TOTAL_APIS] Checking: $API_NAME (v$API_VER)"

    # --- Deployments -> External / Internal ---
    DEPLOYMENTS_JSON=$(publisher_api_get "/apis/${API_ID}/deployments" || true)
    ENV_KIND="Internal"
    DEPLOYED_ENVS_STR=""
    if echo "$DEPLOYMENTS_JSON" | jq -e 'type == "array"' >/dev/null 2>&1; then
        DEPLOYED_ENVS_STR=$(echo "$DEPLOYMENTS_JSON" | jq -r '[.[] | .name] | unique | join(", ")')
        DEPLOYED_ENVS=$(echo "$DEPLOYMENTS_JSON" | jq -r '.[] | .name')
        for env in $DEPLOYED_ENVS; do
            if contains_element "$env" "${EXTERNAL_ENVIRONMENTS[@]}"; then
                ENV_KIND="External"
                break
            fi
        done
    else
        ERR_MSG=$(echo "$DEPLOYMENTS_JSON" | jq -r '.message // "invalid response"' 2>/dev/null || echo "invalid response")
        echo "  Warning: failed to fetch deployments for $API_NAME: $ERR_MSG" >&2
    fi

    # --- API detail -> security scheme, operations, backend URLs ---
    API_DETAIL_JSON=$(publisher_api_get "/apis/${API_ID}" || true)
    if ! echo "$API_DETAIL_JSON" | jq -e 'type == "object" and has("id")' >/dev/null 2>&1; then
        echo "  Warning: failed to fetch details for $API_NAME" >&2
        API_DETAIL_JSON='{}'
    fi

    SECURITY_SCHEMES=$(echo "$API_DETAIL_JSON" | jq -r '.securityScheme[]?' 2>/dev/null)
    HAS_API_KEY=false
    HAS_OAUTH2=false
    while IFS= read -r scheme; do
        if [ "$scheme" == "api_key" ]; then
            HAS_API_KEY=true
        elif [ "$scheme" == "oauth2" ]; then
            HAS_OAUTH2=true
        fi
    done <<< "$SECURITY_SCHEMES"

    if [ "$HAS_API_KEY" = true ] && [ "$HAS_OAUTH2" = true ]; then
        SCHEME_STR="both"
    elif [ "$HAS_API_KEY" = true ]; then
        SCHEME_STR="api_key"
    elif [ "$HAS_OAUTH2" = true ]; then
        SCHEME_STR="oauth2"
    else
        SCHEME_STR="none"
    fi

    # --- Subscriptions (paginated) ---
    SUBS=""
    SUB_OFFSET=0
    SUB_LIMIT=500
    while :; do
        SUBS_JSON=$(publisher_api_get "/subscriptions?apiId=${API_ID}&limit=${SUB_LIMIT}&offset=${SUB_OFFSET}" || true)
        if ! echo "$SUBS_JSON" | jq -e '.list' >/dev/null 2>&1; then
            echo "  Warning: failed to fetch subscriptions for $API_NAME" >&2
            break
        fi
        PAGE_SUBS=$(echo "$SUBS_JSON" | jq -r '[.list[]?.applicationInfo.name] | unique | join("; ")')
        if [ -n "$PAGE_SUBS" ]; then
            if [ -n "$SUBS" ]; then
                SUBS="${SUBS}; ${PAGE_SUBS}"
            else
                SUBS="$PAGE_SUBS"
            fi
        fi
        SUB_COUNT=$(echo "$SUBS_JSON" | jq '.list | length')
        SUB_TOTAL=$(echo "$SUBS_JSON" | jq '.pagination.total // 0')
        SUB_OFFSET=$((SUB_OFFSET + SUB_COUNT))
        if [ "$SUB_COUNT" -eq 0 ] || [ "$SUB_OFFSET" -ge "$SUB_TOTAL" ]; then
            break
        fi
    done

    # --- Emit one row per operation, or a single blank-operation row ---
    printf '%s\n' "$API_DETAIL_JSON" | jq -r \
        --arg publisher "$APIM_BASE_URL" \
        --arg api_name "$API_NAME" \
        --arg scheme "$SCHEME_STR" \
        --arg kind "$ENV_KIND" \
        --arg deployed_envs "$DEPLOYED_ENVS_STR" \
        --arg subs "$SUBS" '
        def joinpath($c; $t):
            ($c // "") as $c0 |
            ($t // "") as $t0 |
            if $t0 == "" then $c0
            elif $c0 == "" then $t0
            else (($c0 | sub("/+$"; "")) + (if ($t0 | startswith("/")) then $t0 else "/" + $t0 end))
            end;

        def endpoint_list($ep):
            if $ep == null then []
            elif ($ep | type) == "array" then
                [ $ep[] | (.url? // empty), (.urls[]? // empty) ]
            else
                [ ($ep.url? // empty), ($ep.urls[]? // empty) ]
            end;

        def backend($d):
            ($d.endpointConfig // {}) as $ec |
            ([ endpoint_list($ec.production_endpoints?)[],
               endpoint_list($ec.sandbox_endpoints?)[] ]
             | map(select(. != null and . != "")) | unique | join("; "));

        . as $detail |
        (backend($detail)) as $backend_url |
        ($detail.operations // []) as $ops |
        if ($ops | length) == 0 then
            [$publisher, $api_name, "", "", $backend_url, $scheme, $kind, $deployed_envs, $subs] | @csv
        else
            $ops[] |
            [$publisher, $api_name, joinpath($detail.context; .target), (.verb // ""),
             $backend_url, $scheme, $kind, $deployed_envs, $subs] | @csv
        end
    ' >> "${OUTPUT_CSV}"

done < <(echo "${APIS_LIST}" | jq -c '.[]')

echo "----------------------------------------"
echo "Done! CSV report generated: ${OUTPUT_CSV}"
echo "----------------------------------------"
