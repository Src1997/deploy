#!/usr/bin/env bash
# ================================================================
# Common: load deploy.env
#
# Env file sets (selected by DEPLOY_TARGET env var):
#   DEPLOY_TARGET unset     -> deploy.env           (local)
#   DEPLOY_TARGET=vm        -> deploy.env.vm        (virtual machine)
#   DEPLOY_TARGET=server-b  -> deploy.env.server-b  (server B)
#   DEPLOY_TARGET=server-c  -> deploy.env.server-c  (server C, 2026-10-16 接入)
#   注：server-a 别名已于 2026-12-23 移除；当前服务器 A 为 Windows 生产 serverA-win，
#       走 pack.ps1 + deploy-to-winvm.ps1，不使用本 Linux 部署脚本
#   其他任意值              -> deploy.env.<target>   (custom target)
#
# Or specify path directly via DEPLOY_ENV_FILE (highest priority):
#   DEPLOY_ENV_FILE=/path/to/custom.env
#
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   # shellcheck source=lib/load-deploy-env.sh
#   source "$SCRIPT_DIR/lib/load-deploy-env.sh"
#   load_deploy_env "$SCRIPT_DIR"
# ================================================================

load_deploy_env() {
    local script_dir="${1:-}"
    local f deploy_root=""

    if [ -n "$script_dir" ]; then
        deploy_root="$(cd "$script_dir/.." 2>/dev/null && pwd || true)"
    fi

    # Determine env file suffix based on DEPLOY_TARGET
    local suffix=""
    case "${DEPLOY_TARGET:-}" in
        server-a)
            echo -e "\033[31m[ERR]\033[0m DEPLOY_TARGET=server-a removed (2026-12-23): 121.41.44.216 is a historical test machine; current server A is Windows serverA-win (204.12.234.50)" >&2
            return 1 ;;
        server-b) suffix=".server-b" ;;
        "")       suffix="" ;;
        *)        suffix=".$DEPLOY_TARGET" ;;  # custom target
    esac
    local env_name="deploy.env${suffix}"

    # Build search list: DEPLOY_ENV_FILE first, then target-specific, then default
    # 搜索链按「离调用点由近到远」排列。
    # ../../ 两档是给 scripts/ops/ 下的脚本用的：本文件在 dist/scripts/lib/，
    # 而 03/04/05 在 dist/scripts/ops/，deploy.env 在 dist/ 根（= ops/../..）。
    for f in "${DEPLOY_ENV_FILE:-}" \
             ${script_dir:+"$script_dir/../${env_name}"} \
             ${script_dir:+"$script_dir/../../${env_name}"} \
             ${deploy_root:+"$deploy_root/${env_name}"} \
             ${deploy_root:+"$deploy_root/../${env_name}"} \
             ${script_dir:+"$script_dir/${env_name}"} \
             "$(pwd)/${env_name}" \
             "${HOME}/deploy-sandbox/${env_name}" \
             "/www/wwwroot/project/${env_name}" \
             ${script_dir:+"$script_dir/../deploy.env"} \
             ${script_dir:+"$script_dir/../../deploy.env"} \
             ${deploy_root:+"$deploy_root/deploy.env"} \
             ${deploy_root:+"$deploy_root/../deploy.env"} \
             ${script_dir:+"$script_dir/deploy.env"} \
             "$(pwd)/deploy.env" \
             "${HOME}/deploy-sandbox/deploy.env" \
             "/www/wwwroot/project/deploy.env"; do
        [ -n "$f" ] && [ -f "$f" ] || continue
        # Preserve env vars that were explicitly set before sourcing deploy.env
        local _dry_run="${DEPLOY_DRY_RUN:-}"
        local _prior_channel="${DEPLOY_CHANNEL:-}"
        set -a
        # Strip CRLF (\r) before sourcing - Windows-edited env files
        # would inject \r into variable values causing garbled errors
        # shellcheck disable=SC1090
        source <(sed 's/\r$//' "$f")
        set +a
        # Restore DRY_RUN if it was explicitly set in environment (overrides deploy.env)
        [ -n "$_dry_run" ] && DEPLOY_DRY_RUN="$_dry_run"
        # ★通道选择权优先级：调用方显式设置（环境变量 / --channel）> env 文件
        #   （否则 deploy.env.vm 里的 DEPLOY_CHANNEL=baota 会把 docker 试点冲掉）
        [ -n "$_prior_channel" ] && export DEPLOY_CHANNEL="$_prior_channel"
        export DEPLOY_ENV_LOADED="$f"
        return 0
    done
    return 1
}

# Fail when secrets are not configured (do not call from --help / read-only probes)
# PG_PASSWORD is required; REDIS_PASSWORD is optional (some servers have no Redis password)
require_deploy_secrets() {
    local missing=0
    if [ -z "${PG_PASSWORD:-}" ] || [ "${PG_PASSWORD}" = "CHANGE_ME" ]; then
        echo -e "\033[31m[ERR]\033[0m PG_PASSWORD not configured. Please: cp deploy.env.example deploy.env and fill in the password" >&2
        missing=1
    fi
    if [ "${REDIS_PASSWORD:-}" = "CHANGE_ME" ]; then
        echo -e "\033[31m[ERR]\033[0m REDIS_PASSWORD is still the CHANGE_ME placeholder. Please: cp deploy.env.example deploy.env and fill in the password (leave empty if no password)" >&2
        missing=1
    fi
    if [ "$missing" -ne 0 ]; then
        echo -e "\033[33m[!]\033[0m Alternatively: export DEPLOY_ENV_FILE=/path/to/deploy.env" >&2
        echo -e "\033[33m[!]\033[0m Or: export DEPLOY_TARGET=server-b  # load deploy.env.server-b" >&2
        [ -n "${DEPLOY_ENV_LOADED:-}" ] && echo -e "\033[33m[!]\033[0m Currently loaded: $DEPLOY_ENV_LOADED (but password is still placeholder)" >&2
        return 1
    fi
    return 0
}
