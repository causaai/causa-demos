#!/usr/bin/env bash
################################################################################
# causa-config ConfigMap overrides for the Quarkus RCA demo.
#
#   inject_causa_config_into_installer  INSTALLER_DIR  KEY=VALUE...
#     Called after the installer is cloned and BEFORE install.sh runs.
#     Rewrites each KEY's value in the cloned installer's
#     manifests/causa/base/configmap.yaml (ConfigMap: causa-config), which
#     install.sh applies together with causa-backend. Only the keys passed
#     are touched; with no KEY=VALUE pairs the manifest is left unchanged.
#
#   restore_installer_causa_config_manifest  INSTALLER_DIR
#     Resets configmap.yaml to the committed version so the next run's
#     `git pull` in clone_repo is not blocked by a locally modified file.
################################################################################

# Source guard
if [[ -n "${CAUSA_CONFIG_LIB_LOADED:-}" ]]; then return 0; fi
readonly CAUSA_CONFIG_LIB_LOADED=1

# Path of the causa-config ConfigMap manifest inside the installer repo.
readonly CAUSA_CONFIG_MANIFEST="manifests/causa/base/configmap.yaml"

# ---------------------------------------------------------------------------
# inject_causa_config_into_installer  INSTALLER_DIR  KEY=VALUE...
# ---------------------------------------------------------------------------
inject_causa_config_into_installer() {
    local installer_dir="$1"; shift
    local manifest="$installer_dir/$CAUSA_CONFIG_MANIFEST"

    [[ $# -eq 0 ]] && return 0

    if [[ ! -f "$manifest" ]]; then
        log_error "Installer has no $CAUSA_CONFIG_MANIFEST — cannot apply causa-config overrides"
        return 1
    fi

    local pair key value injected=()
    for pair in "$@"; do
        key="${pair%%=*}"
        value="${pair#*=}"
        # Values are written as JSON strings, which are valid YAML
        # double-quoted scalars, so any character is escaped safely.
        if ! CFG_KEY="$key" CFG_VALUE="$value" python3 - "$manifest" <<'PYEOF'
import json, os, re, sys
path = sys.argv[1]
key, value = os.environ["CFG_KEY"], os.environ["CFG_VALUE"]
text = open(path).read()
pattern = re.compile(r'^(\s+' + re.escape(key) + r':).*$', re.MULTILINE)
if not pattern.search(text):
    sys.exit(f"{key} not found in {path}")
text = pattern.sub(lambda m: m.group(1) + " " + json.dumps(value), text, count=1)
open(path, "w").write(text)
PYEOF
        then
            log_error "Failed to write $key into $manifest"
            log_error "  Use an installer branch whose causa-config defines $key"
            return 1
        fi
        log_file_only "causa-config override: $key=$value"
        injected+=("$key")
    done

    log_install_success "causa-config overrides applied (${injected[*]})"
}

# ---------------------------------------------------------------------------
# restore_installer_causa_config_manifest  INSTALLER_DIR
# ---------------------------------------------------------------------------
restore_installer_causa_config_manifest() {
    local installer_dir="$1"
    [[ -f "$installer_dir/$CAUSA_CONFIG_MANIFEST" ]] || return 0
    git -C "$installer_dir" diff --quiet -- "$CAUSA_CONFIG_MANIFEST" 2>/dev/null && return 0
    if ! git -C "$installer_dir" checkout -- "$CAUSA_CONFIG_MANIFEST" >>"${LOG_FILE}" 2>&1; then
        log_warning "Could not restore $installer_dir/$CAUSA_CONFIG_MANIFEST"
        return 0
    fi
    log_file_only "Restored $CAUSA_CONFIG_MANIFEST in $installer_dir"
}
