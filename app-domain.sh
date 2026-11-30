#!/bin/bash
set -euo pipefail

# ============================================================
# app-domain — list, add, remove or edit the domains of an app created by add-app
#
# Usage (as the admin user, e.g. ops):
#   sudo app-domain                              list all apps and their domains
#   sudo app-domain <app> [list]                 list an app's domains
#   sudo app-domain <app> add <domain>...        add one or more domains
#   sudo app-domain <app> remove <domain>...     remove one or more domains
#   sudo app-domain <app> edit <old> <new>       replace a domain with another
#
# Each app has one NGINX site file and one SSL certificate, both named after its
# primary domain (the one in /var/lib/server-setup/apps/<app>.conf). If the primary
# domain is removed or edited, the file, certificate and record are renamed too, so
# remove-app keeps working. Every change is all-or-nothing: if NGINX or Certbot
# fails, the previous configuration is restored.
# ============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

info()    { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
section() { echo -e "\n${GREEN}========================================${NC}"; echo -e "${GREEN} $*${NC}"; echo -e "${GREEN}========================================${NC}"; }

CONFIG_FILE="/etc/server-setup.conf"
APPS_DIR="/var/lib/server-setup/apps"
NGINX_CONF_DIR="/etc/nginx/conf.d"
LE_RENEWAL_DIR="/etc/letsencrypt/renewal"

usage() {
    cat <<'EOF'
Usage:
  sudo app-domain                              list all apps and their domains
  sudo app-domain <app> [list]                 list an app's domains
  sudo app-domain <app> add <domain>...        add one or more domains
  sudo app-domain <app> remove <domain>...     remove one or more domains
  sudo app-domain <app> edit <old> <new>       replace a domain with another
EOF
    exit "${1:-1}"
}

# ============================================================
# Helpers
# ============================================================

# Domains served by an NGINX site file, in order, without duplicates or the catch-all "_"
conf_domains() {
    sed -n 's/^[[:space:]]*server_name[[:space:]]\{1,\}\([^;]*\);.*/\1/p' "$1" \
        | tr -s ' \t' '\n\n' | grep -v '^$' | grep -vx '_' | awk '!seen[$0]++' || true
}

valid_domain() {
    [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]
}

# Is the domain served by any NGINX site other than this app's?
domain_used_elsewhere() {
    local domain="$1" own_conf="$2" f
    for f in "$NGINX_CONF_DIR"/*.conf; do
        [[ "$f" == "$own_conf" ]] && continue
        conf_domains "$f" | grep -qxF "$domain" && return 0
    done
    return 1
}

contains() {
    local needle="$1"; shift
    local x
    for x in "$@"; do [[ "$x" == "$needle" ]] && return 0; done
    return 1
}

# The domain must resolve before Let's Encrypt can validate it. A mismatch with this
# server's addresses is only a warning (the server may be behind NAT or a load balancer).
check_dns() {
    local domain="$1" resolved local_ips ip
    resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)"
    [[ -z "$resolved" ]] && error "'$domain' does not resolve yet. Create its DNS A record pointing to this server, wait for it to propagate, then try again."
    local_ips=" $(hostname -I 2>/dev/null || true) "
    for ip in $resolved; do
        [[ "$local_ips" == *" $ip "* ]] && return 0
    done
    warn "'$domain' resolves to $(echo "$resolved" | tr '\n' ' ')but this server's addresses are:${local_ips}"
    warn "That's fine behind NAT or a load balancer; otherwise fix the DNS record first."
}

list_app() {
    local name="$1" record="${APPS_DIR}/$1.conf" primary conf
    primary="$(sed -n 's/^DOMAIN=//p' "$record")"
    conf="${NGINX_CONF_DIR}/${primary}.conf"
    if [[ ! -f "$conf" ]]; then
        echo "  $name: (no NGINX site at $conf)"
        return
    fi
    local d cert
    echo "  $name:"
    while read -r d; do
        [[ "$d" == "$primary" ]] && echo "    $d (primary)" || echo "    $d"
    done < <(conf_domains "$conf")
    if [[ -f "${LE_RENEWAL_DIR}/${primary}.conf" ]]; then
        cert="$(certbot certificates --cert-name "$primary" 2>/dev/null | sed -n 's/^[[:space:]]*Domains: //p' | head -1)"
        echo "    certificate: ${cert:-$primary}"
    else
        echo "    certificate: none"
    fi
}

# ============================================================
# Pre-flight checks
# ============================================================

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage 0
[[ $EUID -ne 0 ]] && error "This script must be run as root. Try: sudo app-domain ..."
[[ -f "$CONFIG_FILE" ]] || error "$CONFIG_FILE not found. Run setup.sh on this server first."
# shellcheck source=/dev/null
source "$CONFIG_FILE"
export PATH="/usr/local/bin:$PATH"
for CMD in nginx certbot python3; do
    command -v "$CMD" >/dev/null 2>&1 || error "'$CMD' not found."
done

# One domain change at a time
exec 9>/run/app-domain.lock
flock -n 9 || error "Another app-domain run is in progress."

# --- No app given: list everything ---
if [[ $# -eq 0 ]]; then
    compgen -G "${APPS_DIR}/*.conf" >/dev/null || { info "No apps on this server yet. Add one with: sudo add-app"; exit 0; }
    info "Apps and domains:"
    for F in "${APPS_DIR}"/*.conf; do list_app "$(basename "$F" .conf)"; done
    exit 0
fi

APP_NAME="$1"; shift
ACTION="${1:-list}"; [[ $# -gt 0 ]] && shift
[[ "$APP_NAME" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || error "Invalid app name '$APP_NAME'."
RECORD="${APPS_DIR}/${APP_NAME}.conf"
[[ -f "$RECORD" ]] || error "'$APP_NAME' is not an app created by add-app (no $RECORD)."

if [[ "$ACTION" == "list" ]]; then
    [[ $# -eq 0 ]] || usage
    list_app "$APP_NAME"
    exit 0
fi

PRIMARY="$(sed -n 's/^DOMAIN=//p' "$RECORD")"
[[ -n "$PRIMARY" ]] || error "No DOMAIN in $RECORD."
CONF="${NGINX_CONF_DIR}/${PRIMARY}.conf"
[[ -f "$CONF" ]] || error "NGINX site $CONF not found. It must be named after the app's primary domain ($PRIMARY)."
nginx -t &>/dev/null || error "The current NGINX configuration has errors (see: sudo nginx -t). Fix them first."

mapfile -t CURRENT < <(conf_domains "$CONF")
[[ ${#CURRENT[@]} -gt 0 ]] || error "No server_name found in $CONF."

# ============================================================
# Work out the new domain list
# ============================================================

ADDED=(); REMOVED=(); RENAMED_FROM=""; RENAMED_TO=""
NEW=("${CURRENT[@]}")

normalize() { local d="${1,,}"; d="${d%.}"; echo "$d"; }

case "$ACTION" in
    add)
        [[ $# -ge 1 ]] || usage
        for RAW in "$@"; do
            D="$(normalize "$RAW")"
            valid_domain "$D" || error "Invalid domain '$RAW'."
            contains "$D" "${NEW[@]}" && error "'$D' is already a domain of '$APP_NAME'."
            domain_used_elsewhere "$D" "$CONF" && error "'$D' is already used by another site in $NGINX_CONF_DIR."
            NEW+=("$D"); ADDED+=("$D")
        done
        ;;
    remove)
        [[ $# -ge 1 ]] || usage
        for RAW in "$@"; do
            D="$(normalize "$RAW")"
            contains "$D" "${CURRENT[@]}" || error "'$D' is not a domain of '$APP_NAME'."
            REMOVED+=("$D")
        done
        KEEP=()
        for D in "${NEW[@]}"; do contains "$D" "${REMOVED[@]}" || KEEP+=("$D"); done
        [[ ${#KEEP[@]} -gt 0 ]] || error "Can't remove every domain of '$APP_NAME'. To remove the app itself: sudo remove-app $APP_NAME"
        NEW=("${KEEP[@]}")
        ;;
    edit)
        [[ $# -eq 2 ]] || usage
        RENAMED_FROM="$(normalize "$1")"; RENAMED_TO="$(normalize "$2")"
        contains "$RENAMED_FROM" "${CURRENT[@]}" || error "'$RENAMED_FROM' is not a domain of '$APP_NAME'."
        valid_domain "$RENAMED_TO" || error "Invalid domain '$2'."
        contains "$RENAMED_TO" "${CURRENT[@]}" && error "'$RENAMED_TO' is already a domain of '$APP_NAME'."
        domain_used_elsewhere "$RENAMED_TO" "$CONF" && error "'$RENAMED_TO' is already used by another site in $NGINX_CONF_DIR."
        for i in "${!NEW[@]}"; do [[ "${NEW[$i]}" == "$RENAMED_FROM" ]] && NEW[i]="$RENAMED_TO"; done
        ;;
    *)
        usage
        ;;
esac

# Primary domain: unchanged if kept; follows an edit; otherwise the first remaining domain
if contains "$PRIMARY" "${NEW[@]}"; then
    NEW_PRIMARY="$PRIMARY"
elif [[ "$RENAMED_FROM" == "$PRIMARY" ]]; then
    NEW_PRIMARY="$RENAMED_TO"
else
    NEW_PRIMARY="${NEW[0]}"
fi
NEW_CONF="${NGINX_CONF_DIR}/${NEW_PRIMARY}.conf"
[[ "$NEW_CONF" != "$CONF" && -e "$NEW_CONF" ]] && error "$NEW_CONF already exists."

for D in "${ADDED[@]}" ${RENAMED_TO:+"$RENAMED_TO"}; do check_dns "$D"; done

# ============================================================
# Confirm
# ============================================================

section "Domains of '$APP_NAME'"
echo "  Current: ${CURRENT[*]}"
echo "  New:     ${NEW[*]}"
[[ "$NEW_PRIMARY" != "$PRIMARY" ]] && echo "  Primary: $PRIMARY → $NEW_PRIMARY (NGINX site, certificate and app record are renamed)"
echo "  SSL:     certificate '$NEW_PRIMARY' will cover: ${NEW[*]}"
echo ""
read -rp "Apply? [y/N]: " CONFIRM
[[ "${CONFIRM,,}" != "y" ]] && error "Aborted by user. Nothing changed."

# ============================================================
# 1. NGINX
# ============================================================

section "1. NGINX"

BACKUP_DIR="$(mktemp -d)"
cp -p "$CONF" "$BACKUP_DIR/site.conf"
NEW_CERT_EXISTED=false
[[ -f "${LE_RENEWAL_DIR}/${NEW_PRIMARY}.conf" ]] && NEW_CERT_EXISTED=true

restore() {
    warn "Restoring the previous NGINX configuration ..."
    [[ "$NEW_CONF" != "$CONF" ]] && rm -f "$NEW_CONF"
    cp -p "$BACKUP_DIR/site.conf" "$CONF"
    if nginx -t &>/dev/null; then systemctl reload nginx; fi
    # Don't leave behind a certificate that was issued for a rename that didn't complete
    if [[ "$NEW_PRIMARY" != "$PRIMARY" && "$NEW_CERT_EXISTED" == false && -f "${LE_RENEWAL_DIR}/${NEW_PRIMARY}.conf" ]]; then
        certbot delete --cert-name "$NEW_PRIMARY" --non-interactive &>/dev/null || true
    fi
    rm -rf "$BACKUP_DIR"
}

# Rewrite the site: every server_name lists the new domains; Certbot's per-domain
# "if ($host = ...)" redirects are dropped, renamed or copied to match.
TMP_CONF="$(mktemp)"
python3 - "$CONF" "$TMP_CONF" "${NEW[*]}" "${REMOVED[*]:-}" "${ADDED[*]:-}" "$RENAMED_FROM" "$RENAMED_TO" <<'PY'
import re, sys

src, dst, new, removed, added, ren_from, ren_to = sys.argv[1:8]
new, removed, added = new.split(), removed.split(), added.split()
text = open(src).read()

# server_name lines (keep a catch-all "_" untouched, keep trailing comments)
def server_name(m):
    if m.group(2).split() == ["_"]:
        return m.group(0)
    return m.group(1) + " ".join(new) + m.group(3)
text = re.sub(r"^([ \t]*server_name[ \t]+)([^;]*)(;)", server_name, text, flags=re.M)

def if_block(domain):
    return re.compile(r"^[ \t]*if \(\$host = " + re.escape(domain) + r"\) \{[^}]*\}[^\n]*\n", re.M)

for d in removed:
    text = if_block(d).sub("", text)

if ren_from:
    text = re.sub(r"(if \(\$host = )" + re.escape(ren_from) + r"(\))", r"\g<1>" + ren_to + r"\g<2>", text)

# New domains get a copy of an existing Certbot redirect, if the site has one
template = re.search(r"^[ \t]*if \(\$host = ([^)\s]+)\) \{[^}]*\}[^\n]*\n", text, re.M)
if template:
    copies = "".join(
        template.group(0).replace("$host = " + template.group(1) + ")", "$host = " + d + ")")
        for d in added
    )
    text = text[: template.end()] + copies + text[template.end():]

# Certbot leaves blank lines behind each time it edits a file; keep at most one
text = re.sub(r"\n[ \t]*(\n[ \t]*)+\n", "\n\n", text)

open(dst, "w").write(text)
PY

[[ "$NEW_CONF" != "$CONF" ]] && rm -f "$CONF"
install -m 644 -o root -g root "$TMP_CONF" "$NEW_CONF"
rm -f "$TMP_CONF"

if ! nginx -t; then
    restore
    error "NGINX rejected the new configuration. Nothing changed."
fi
systemctl reload nginx
info "NGINX now serves: ${NEW[*]}"

# ============================================================
# 2. SSL certificate
# ============================================================

section "2. SSL Certificate"

CERTBOT_DOMAINS=()
for D in "${NEW[@]}"; do CERTBOT_DOMAINS+=(-d "$D"); done

info "Requesting certificate '$NEW_PRIMARY' for: ${NEW[*]} ..."
if ! certbot --nginx --non-interactive --agree-tos --email "${SSL_EMAIL:?SSL_EMAIL missing from $CONFIG_FILE}" \
        --cert-name "$NEW_PRIMARY" "${CERTBOT_DOMAINS[@]}" --expand --redirect; then
    restore
    error "Certbot failed (usually DNS not pointing here yet). The previous configuration was restored; nothing changed."
fi

if ! nginx -t; then
    restore
    error "NGINX rejected the configuration after Certbot. The previous configuration was restored."
fi
systemctl reload nginx

if [[ "$NEW_PRIMARY" != "$PRIMARY" && -f "${LE_RENEWAL_DIR}/${PRIMARY}.conf" ]]; then
    certbot delete --cert-name "$PRIMARY" --non-interactive \
        && info "Deleted old certificate '$PRIMARY'." \
        || warn "Could not delete old certificate. Run: sudo certbot delete --cert-name $PRIMARY"
fi
rm -rf "$BACKUP_DIR"

# ============================================================
# 3. App record
# ============================================================

if [[ "$NEW_PRIMARY" != "$PRIMARY" ]]; then
    sed -i "s/^DOMAIN=.*/DOMAIN=$(printf '%q' "$NEW_PRIMARY")/" "$RECORD"
    info "App record updated: primary domain is now $NEW_PRIMARY."
fi

# ============================================================
# Done
# ============================================================

section "Done"

list_app "$APP_NAME"
echo ""
[[ ${#REMOVED[@]} -gt 0 || -n "$RENAMED_FROM" ]] \
    && info "Remove the DNS records of domains you no longer use: ${REMOVED[*]:-}${RENAMED_FROM:+ $RENAMED_FROM}"
if [[ "$NEW_PRIMARY" != "$PRIMARY" ]]; then
    warn "If the app uses its domain (DOMAIN in /var/www/${APP_NAME}/ecosystem.config.js, .env, CORS, cookies, OAuth redirects),"
    warn "update it as ${DEPLOY_USER:-deploy} and restart:"
    echo "       sudo -u ${APP_NAME} pm2 startOrRestart /var/www/${APP_NAME}/ecosystem.config.js --update-env && sudo -u ${APP_NAME} pm2 save"
    echo "     Static sites: rebuild and redeploy if the domain is built into the app."
fi
