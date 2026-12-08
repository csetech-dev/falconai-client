#!/usr/bin/env bash
# Let the nginx on THIS server (the one in front of the FalconAI gateway, e.g. imasapp) accept Video Intel
# uploads: a request body up to 2 GB, and time for core to forward it before it answers.
#
#   sudo bash scripts/deploy/front-nginx-upload-limit.sh status
#   sudo bash scripts/deploy/front-nginx-upload-limit.sh apply --dry-run
#   sudo bash scripts/deploy/front-nginx-upload-limit.sh apply --yes        # from the Technical Panel too
#   sudo bash scripts/deploy/front-nginx-upload-limit.sh rollback --yes
#
# It adds one file, /etc/nginx/conf.d/falcon-video-upload.conf (http level), with:
#   client_max_body_size <N>m   (nginx's default is 1 MB: Video Intel uploads failed with 413)
#   proxy_send_timeout / proxy_read_timeout 1800s   (core answers only after forwarding the video)
# Raising the size for the whole nginx is safe: the FalconAI gateway behind it still limits every route
# to its own size (50 MB, the upload route 2 GB). Nothing else in nginx is edited. A server or location
# block that sets its own client_max_body_size keeps it: those are listed as warnings.
# Exit codes: 0 done or unchanged · 2 refused before any change · 4 applied but verify failed
#             (rollback printed) · 5 failed while applying (rolled back, nothing left changed)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=monitoring-setup-lib.sh
source "${SCRIPT_DIR}/monitoring-setup-lib.sh"

CONF_DIR="${NGINX_CONF_DIR:-/etc/nginx/conf.d}"
CONF_FILE="${CONF_DIR}/falcon-video-upload.conf"
MAX_MB=2048
EXIT_APPLY=5

ACTION="${1:-}"; shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) MSL_DRY_RUN=1; shift ;;
    --yes) MSL_ASSUME_YES=1; shift ;;
    --max-mb) MAX_MB="${2:-}"; shift 2 || true ;;
    *) msl_fail "$MSL_EXIT_PREFLIGHT" "unknown argument: $1" ;;
  esac
done
[[ "$ACTION" =~ ^(status|apply|rollback)$ ]] || msl_fail "$MSL_EXIT_PREFLIGHT" "usage: $0 status|apply|rollback [--dry-run] [--yes] [--max-mb N]"
[[ "$MAX_MB" =~ ^[0-9]+$ && "$MAX_MB" -ge 1 && "$MAX_MB" -le 20480 ]] || msl_fail "$MSL_EXIT_PREFLIGHT" "--max-mb must be a number of megabytes (1-20480)"

desired() {
  cat <<EOF
# Managed by FalconAI scripts/deploy/front-nginx-upload-limit.sh. Remove with: ... rollback --yes
# Video Intel uploads (whole video files) go through this nginx to the FalconAI gateway, which still
# limits every other route to its own size.
client_max_body_size ${MAX_MB}m;
proxy_send_timeout 1800s;
proxy_read_timeout 1800s;
EOF
}

msl_require_root
command -v nginx > /dev/null 2>&1 || msl_fail "$MSL_EXIT_PREFLIGHT" \
  "nginx is not installed on this host (or not on PATH). Run this on the server whose nginx answers with 413. Nothing changed"

full="$(nginx -T 2>&1)" || msl_fail "$MSL_EXIT_PREFLIGHT" \
  "nginx's current configuration does not pass 'nginx -t'; fix that first (nothing changed): $(tail -n 3 <<<"$full" | tr '\n' ' ')"

# The file only takes effect if nginx includes this directory at http level (Debian/Ubuntu default).
grep -Eq "^[[:space:]]*include[[:space:]]+${CONF_DIR//\//\\/}/\*(\.conf)?;" <<<"$full" || msl_fail "$MSL_EXIT_PREFLIGHT" \
  "nginx does not include ${CONF_DIR}/*.conf, so a file there would be ignored. Add 'client_max_body_size ${MAX_MB}m;' to the FalconAI server block by hand. Nothing changed"

# Other client_max_body_size settings (outside our file): a server or location block with its own value keeps it.
others="$(awk -v ours="$CONF_FILE" '
  /^# configuration file / { file = $4; sub(/:$/, "", file); next }
  file != ours {
    line = $0; sub(/#.*/, "", line)
    while (match(line, /client_max_body_size[[:space:]]+[^;[:space:]]+/)) {
      print file ": " substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
    }
  }' <<<"$full")"

report_others() {
  [[ -z "$others" ]] && return 0
  echo "WARN  other client_max_body_size settings found; a server or location block with its own value keeps it:"
  sed 's/^/        /' <<<"$others"
}

current=""; [[ -f "$CONF_FILE" ]] && current="$(cat "$CONF_FILE")"

if [[ "$ACTION" == status ]]; then
  if [[ -z "$current" ]]; then echo "front nginx upload limit: not set by this script (nginx default 1 MB unless set elsewhere)"
  elif [[ "$current" == "$(desired)" ]]; then echo "front nginx upload limit: ${MAX_MB} MB, timeouts 1800s (${CONF_FILE})"
  else echo "front nginx upload limit: ${CONF_FILE} exists with other settings:"; sed 's/^/        /' <<<"$current"; fi
  report_others
  exit 0
fi

reload_nginx() {
  if command -v systemctl > /dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then systemctl reload nginx
  else nginx -s reload; fi
}

if [[ "$ACTION" == rollback ]]; then
  if [[ ! -f "$CONF_FILE" ]]; then msl_step "rollback" unchanged "${CONF_FILE} is not there"; exit 0; fi
  if [[ "$MSL_DRY_RUN" -eq 1 ]]; then msl_step "rollback" planned "remove ${CONF_FILE}, nginx -t, reload"; exit 0; fi
  msl_confirm "Remove ${CONF_FILE} and reload nginx (uploads go back to nginx's 1 MB default)?"
  saved="$(mktemp)"; cp -p "$CONF_FILE" "$saved"; rm -f "$CONF_FILE"
  if ! out="$(nginx -t 2>&1)"; then
    cp -p "$saved" "$CONF_FILE"; rm -f "$saved"
    msl_fail "$EXIT_APPLY" "nginx -t failed without the file, so it was put back (nothing changed): $(tail -n 2 <<<"$out" | tr '\n' ' ')"
  fi
  rm -f "$saved"; reload_nginx
  msl_step "rollback" changed "removed ${CONF_FILE}; nginx reloaded"
  exit 0
fi

# apply
if [[ "$current" == "$(desired)" ]]; then
  msl_step "upload limit" unchanged "${MAX_MB} MB, timeouts 1800s (${CONF_FILE})"
  report_others
  exit 0
fi
# Room for nginx to spool a whole upload to disk before passing it on.
tmpdir="/var/lib/nginx"; [[ -d "$tmpdir" ]] || tmpdir="/var"
free_mb="$(df -Pm "$tmpdir" 2>/dev/null | awk 'NR == 2 { print $4 }')"
if [[ -n "$free_mb" && "$free_mb" -lt $((MAX_MB + 512)) ]]; then
  echo "WARN  only ${free_mb} MB free under ${tmpdir}; nginx spools each upload there (up to ${MAX_MB} MB each)"
fi

if [[ "$MSL_DRY_RUN" -eq 1 ]]; then
  msl_step "upload limit" planned "write ${CONF_FILE}, nginx -t, reload:"
  desired | sed 's/^/        /'
  report_others
  exit 0
fi
msl_confirm "Write ${CONF_FILE} (uploads up to ${MAX_MB} MB, proxy timeouts 1800s) and reload nginx?"

had_file=0; saved=""
if [[ -f "$CONF_FILE" ]]; then had_file=1; saved="$(mktemp)"; cp -p "$CONF_FILE" "$saved"; fi
put_back() {
  if [[ "$had_file" -eq 1 ]]; then cp -p "$saved" "$CONF_FILE"; else rm -f "$CONF_FILE"; fi
  [[ -n "$saved" ]] && rm -f "$saved"
  return 0
}
mkdir -p "$CONF_DIR"
desired > "$CONF_FILE"
if ! out="$(nginx -t 2>&1)"; then
  put_back
  msl_fail "$EXIT_APPLY" "nginx -t rejected the new file, so it was removed again (nothing changed). Likely one of these is already set at http level elsewhere; set the size by hand there instead: $(tail -n 2 <<<"$out" | tr '\n' ' ')"
fi
if ! reload_nginx; then
  put_back
  nginx -t > /dev/null 2>&1 && reload_nginx || true
  msl_fail "$EXIT_APPLY" "nginx reload failed, so the file was removed again; check 'systemctl status nginx'"
fi
[[ -n "$saved" ]] && rm -f "$saved"

# Verify: the running configuration now holds our setting.
if ! nginx -T 2>/dev/null | grep -q "client_max_body_size ${MAX_MB}m;"; then
  msl_fail "$MSL_EXIT_VERIFY" "nginx was reloaded but its configuration does not show the new limit. Undo with: sudo bash ${SCRIPT_DIR}/front-nginx-upload-limit.sh rollback --yes"
fi
msl_step "upload limit" changed "uploads up to ${MAX_MB} MB, proxy timeouts 1800s (${CONF_FILE}); nginx reloaded"
report_others
echo "Check from any machine: a 5 MB POST to https://<app-domain>/api/core/ai-analysis/video/upload should give 401, not 413."
