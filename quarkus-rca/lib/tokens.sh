#!/usr/bin/env bash
################################################################################
# API token helpers for the Quarkus RCA demo.
#
#   validate_tokens_config  TOKENS_ENV_FILE
#     Checks tokens.env before any deployment starts. tokens.env is optional:
#     a missing file or empty GITHUB_TOKEN only produces a warning.
#
#   inject_tokens_into_installer  TOKENS_ENV_FILE  INSTALLER_DIR
#     Called after the installer is cloned and BEFORE install.sh runs.
#     Writes the token values into the cloned installer's
#     manifests/causa/base/secret-tokens.yaml (Secret: causa-tokens-secrets),
#     which install.sh applies together with causa-backend. The backend
#     loads the Secret via envFrom, so GITHUB_TOKEN is set on first start.
################################################################################

# Source guard
if [[ -n "${TOKENS_LIB_LOADED:-}" ]]; then return 0; fi
readonly TOKENS_LIB_LOADED=1

# Keys copied from tokens.env into the Secret manifest.
readonly TOKENS_KEYS=(GITHUB_TOKEN)

# Path of the Secret manifest inside the installer repo.
readonly TOKENS_SECRET_MANIFEST="manifests/causa/base/secret-tokens.yaml"

# _read_token  TOKENS_ENV_FILE  KEY
# Prints KEY's value from tokens.env, read in a subshell so the parent
# environment is not polluted.
_read_token() {
    local file="$1" key="$2"
    bash -c "set -a; source \"\$1\"; printf '%s' \"\${$key:-}\"" _ "$file"
}

# ---------------------------------------------------------------------------
# validate_tokens_config  TOKENS_ENV_FILE
# ---------------------------------------------------------------------------
validate_tokens_config() {
    local tokens_env_file="$1"

    if [[ ! -f "$tokens_env_file" ]]; then
        log_warning "tokens.env not found — GitHub MCP will run without a token"
        log_warning "  cp $(dirname "$tokens_env_file")/tokens.env.example $tokens_env_file"
        log_file_only "tokens.env not found: $tokens_env_file"
        return 0
    fi

    if ! bash -c 'set -a; source "$1"' _ "$tokens_env_file" >>"${LOG_FILE}" 2>&1; then
        log_error "Failed to parse $tokens_env_file — check its syntax"
        return 1
    fi

    if [[ -z "$(_read_token "$tokens_env_file" GITHUB_TOKEN)" ]]; then
        log_warning "GITHUB_TOKEN is empty in $tokens_env_file — GitHub MCP will run without a token"
    fi

    log_file_only "tokens.env validation passed: $tokens_env_file"
    return 0
}

# ---------------------------------------------------------------------------
# inject_tokens_into_installer  TOKENS_ENV_FILE  INSTALLER_DIR
# ---------------------------------------------------------------------------
inject_tokens_into_installer() {
    local tokens_env_file="$1"
    local installer_dir="$2"
    local manifest="$installer_dir/$TOKENS_SECRET_MANIFEST"

    if [[ ! -f "$tokens_env_file" ]]; then
        log_file_only "tokens.env not found — leaving $manifest unchanged"
        return 0
    fi

    if [[ ! -f "$manifest" ]]; then
        log_warning "Installer has no $TOKENS_SECRET_MANIFEST — tokens from tokens.env not applied"
        log_warning "  Use an installer branch that includes causa-tokens-secrets"
        return 0
    fi

    # Token values go to python3 via the environment (not argv) so they never
    # appear in ps output. Values are written as JSON strings, which are valid
    # YAML double-quoted scalars, so any character is escaped safely.
    local key injected=()
    for key in "${TOKENS_KEYS[@]}"; do
        local value
        value=$(_read_token "$tokens_env_file" "$key")
        [[ -z "$value" ]] && continue
        if ! TOKEN_KEY="$key" TOKEN_VALUE="$value" python3 - "$manifest" <<'PYEOF'
import json, os, re, sys
path = sys.argv[1]
key, value = os.environ["TOKEN_KEY"], os.environ["TOKEN_VALUE"]
text = open(path).read()
pattern = re.compile(r'^(\s+' + re.escape(key) + r':).*$', re.MULTILINE)
if not pattern.search(text):
    sys.exit(f"{key} not found in {path}")
text = pattern.sub(lambda m: m.group(1) + " " + json.dumps(value), text, count=1)
open(path, "w").write(text)
PYEOF
        then
            log_error "Failed to write $key into $manifest"
            return 1
        fi
        injected+=("$key")
    done

    if [[ ${#injected[@]} -gt 0 ]]; then
        chmod 600 "$manifest"
        log_install_success "Tokens from tokens.env added to causa-tokens-secrets (${injected[*]})"
    else
        log_file_only "tokens.env has no non-empty tokens — causa-tokens-secrets left empty"
    fi
}

# ---------------------------------------------------------------------------
# restore_installer_tokens_manifest  INSTALLER_DIR
#
# Called right after install.sh returns. Resets secret-tokens.yaml to the
# committed placeholder so the token does not stay on disk and the next run's
# `git pull` in clone_repo is not blocked by a locally modified file.
# ---------------------------------------------------------------------------
restore_installer_tokens_manifest() {
    local installer_dir="$1"
    [[ -f "$installer_dir/$TOKENS_SECRET_MANIFEST" ]] || return 0
    if ! git -C "$installer_dir" checkout -- "$TOKENS_SECRET_MANIFEST" >>"${LOG_FILE}" 2>&1; then
        log_warning "Could not restore $installer_dir/$TOKENS_SECRET_MANIFEST — it may still contain your token"
        return 0
    fi
    log_file_only "Restored $TOKENS_SECRET_MANIFEST in $installer_dir"
}
