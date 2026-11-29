#!/bin/bash
# ============================================================================
#  EYAD TECH - VPN Manager (SSH / VLESS / VMess / Trojan / Shadowsocks)
#  Supported: Ubuntu 20.04 / 22.04 / 24.04 LTS (Debian 10+ also works)
#  Usage    : bash <(curl -sL https://raw.githubusercontent.com/USER/REPO/main/install.sh)
#  After install, type:  menu
# ============================================================================

SCRIPT_URL="https://raw.githubusercontent.com/abdessamadzlmadofisyale-cell/eyadtech/main/install.sh"
SCRIPT_VERSION="v2.0"
SCRIPT_BUILD="${SCRIPT_VERSION}-r3"   # bump to force the auto-update on existing servers
OWNER_NAME="EYAD TECH"      # يظهر فـ خانة OWNER (بدّلو بـ t.me/اسمك إلا بغيتي)

# ---------------------------- Colors ----------------------------------------
R='\033[1;31m'; G='\033[1;32m'; Y='\033[1;33m'; B='\033[1;34m'
M='\033[1;35m'; C='\033[1;36m'; W='\033[1;37m'; N='\033[0m'

# ---------------------------- Paths / Constants -----------------------------
APP_DIR="/etc/eyadtech"
DOMAIN_FILE="/etc/eyadtech_domain"
DB_FILE="$APP_DIR/xray_users.db"          # proto|name|expiry
FLAG_FILE="$APP_DIR/.installed"
XRAY_CONF="/usr/local/etc/xray/config.json"
NGINX_CONF="/etc/nginx/conf.d/eyadtech.conf"
LOG_FILE="/var/log/eyadtech_install.log"
INFO_FILE="$APP_DIR/server_info"          # cached: ip / isp / city

# proto -> local port / ws path (Nginx proxies these on 80/443)
PORT_VLESS=10001; PORT_VMESS=10002; PORT_TROJAN=10003; PORT_SS=10004
PORT_SSHWS=10005                           # local SSH-over-WebSocket bridge
NGINX_EXTRA_PORTS="8080 8880 2052 2082 2086 2095"   # extra no-TLS ports (Cloudflare HTTP ports)

SS_METHOD="aes-256-gcm"

# ---------------------------- Small helpers ---------------------------------
ok()   { echo -e "${G}[OK]${N} $*"; }
info() { echo -e "${C}[*]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[X]${N} $*"; }
pause() { echo; read -rp "$(echo -e "${Y}Press Enter to continue...${N}")" _; }

check_root() {
    if [[ $EUID -ne 0 ]]; then
        err "This script must be run as root. Use: sudo -i"
        exit 1
    fi
}

check_os() {
    # shellcheck disable=SC1091
    . /etc/os-release 2>/dev/null
    case "${ID:-}" in
        ubuntu|debian) ;;
        *) err "Unsupported OS. Use Ubuntu 20.04/22.04/24.04 or Debian."; exit 1 ;;
    esac
}

run_step() {
    local msg="$1"; shift
    printf "${C}[*]${N} %-45s" "$msg ..."
    if "$@" >>"$LOG_FILE" 2>&1; then
        echo -e "${G}DONE${N}"
    else
        echo -e "${R}FAILED${N}  (see $LOG_FILE)"
        return 1
    fi
}

valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]{3,32}$ ]]; }

load_server_info() {
    [[ -n "$SERVER_IP" ]] && return
    if [[ -f "$INFO_FILE" && -n "$(find "$INFO_FILE" -mmin -1440 2>/dev/null)" ]]; then
        { IFS= read -r SERVER_IP; IFS= read -r SERVER_ISP; IFS= read -r SERVER_CITY; } < "$INFO_FILE"
    fi
    if [[ -z "$SERVER_IP" ]]; then
        SERVER_IP="$(curl -s4 --max-time 6 ifconfig.me 2>/dev/null)"
        [[ -z "$SERVER_IP" ]] && SERVER_IP="$(curl -s4 --max-time 6 api.ipify.org 2>/dev/null)"
        [[ "$SERVER_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || SERVER_IP=""
        if [[ -n "$SERVER_IP" ]]; then
            SERVER_ISP="$(curl -s --max-time 5 ipinfo.io/org 2>/dev/null | sed 's/^AS[0-9]* //')"
            SERVER_CITY="$(curl -s --max-time 5 ipinfo.io/city 2>/dev/null)"
            [[ "$SERVER_ISP"  == *[\{\<]* ]] && SERVER_ISP=""
            [[ "$SERVER_CITY" == *[\{\<]* ]] && SERVER_CITY=""
            mkdir -p "$APP_DIR"
            printf '%s\n%s\n%s\n' "$SERVER_IP" "$SERVER_ISP" "$SERVER_CITY" > "$INFO_FILE"
        fi
    fi
    [[ -z "$SERVER_IP"   ]] && SERVER_IP="Unknown"
    [[ -z "$SERVER_ISP"  ]] && SERVER_ISP="Unknown"
    [[ -z "$SERVER_CITY" ]] && SERVER_CITY="Unknown"
}

get_ip() { load_server_info; echo "$SERVER_IP"; }

valid_domain() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; }

# returns 0 only if the domain's A record points to this server
check_domain_dns() {
    local d="$1" ip resolved
    valid_domain "$d" || { err "Invalid domain format."; return 1; }
    ip="$(get_ip)"
    resolved="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')"
    if grep -qx "$ip" <<< "$resolved"; then
        ok "DNS check passed ($d -> $ip)"; return 0
    fi
    err "Domain does NOT point to this server."
    echo -e "  ${Y}Server IP         :${N} $ip"
    echo -e "  ${Y}Domain resolves to:${N} ${resolved:-nothing (no A record)}"
    if [[ -n "$resolved" ]] && is_cf_ip "$(head -1 <<<"$resolved")"; then
        warn "This domain is proxied by Cloudflare (orange cloud). Set it to 'DNS only' until SSL is issued."
    fi
    warn "Set the A record to $ip (Cloudflare: 'DNS only'), wait a bit, then retry."
    return 1
}

get_domain() { [[ -s "$DOMAIN_FILE" ]] && tr -d '[:space:]' < "$DOMAIN_FILE"; }

# name of the Let's Encrypt lineage that holds the main domain's certificate
cert_name() {
    local d n; d="$(get_domain)"; [[ -n "$d" ]] || return 1
    if [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then echo "$d"; return 0; fi
    for n in $(ls -1dt /etc/letsencrypt/live/"$d"-* 2>/dev/null); do
        [[ -f "$n/fullchain.pem" && -f "$n/privkey.pem" ]] && { basename "$n"; return 0; }
    done
    return 1
}

has_tls() { cert_name >/dev/null 2>&1; }

get_host() {
    local d; d="$(get_domain)"
    [[ -n "$d" ]] && echo "$d" || get_ip
}

# ============================================================================
#  INSTALLATION
# ============================================================================
install_packages() {
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get update -y &&
    apt-get upgrade -y -o Dpkg::Options::="--force-confold" &&
    apt-get install -y nginx curl jq socat certbot python3-certbot-nginx \
        dnsutils ufw openssl cron lsb-release
}

install_xray() {
    bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install \
        && [[ -x /usr/local/bin/xray ]]
}

configure_ssh() {
    local f
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -f "$f" ]] || continue
        sed -i -E 's/^\s*#?\s*PasswordAuthentication\s+.*/PasswordAuthentication yes/' "$f"
    done
    grep -qE '^PasswordAuthentication yes' /etc/ssh/sshd_config || echo "PasswordAuthentication yes" >> /etc/ssh/sshd_config
    grep -qE '^\s*AllowTcpForwarding' /etc/ssh/sshd_config || echo "AllowTcpForwarding yes" >> /etc/ssh/sshd_config
    sshd -t && { systemctl restart ssh 2>/dev/null || systemctl restart sshd; }
}

write_xray_config() {
    mkdir -p "$(dirname "$XRAY_CONF")"
    if [[ -f "$XRAY_CONF" ]] && jq -e '.inbounds[] | select(.tag=="vless-ws")' "$XRAY_CONF" >/dev/null 2>&1; then
        # our config already exists: keep it (and its users)
        xray run -test -c "$XRAY_CONF" && systemctl enable xray && systemctl restart xray
        return
    fi
    cat > "$XRAY_CONF" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-ws", "listen": "127.0.0.1", "port": $PORT_VLESS, "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/vless" } }
    },
    {
      "tag": "vmess-ws", "listen": "127.0.0.1", "port": $PORT_VMESS, "protocol": "vmess",
      "settings": { "clients": [] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/vmess" } }
    },
    {
      "tag": "trojan-ws", "listen": "127.0.0.1", "port": $PORT_TROJAN, "protocol": "trojan",
      "settings": { "clients": [] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/trojan" } }
    },
    {
      "tag": "ss-ws", "listen": "127.0.0.1", "port": $PORT_SS, "protocol": "shadowsocks",
      "settings": { "clients": [], "network": "tcp,udp" },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/ss" } }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
EOF
    chmod 644 "$XRAY_CONF"
    xray run -test -c "$XRAY_CONF" && systemctl enable xray && systemctl restart xray
}

# $1 = server_name(s) (domain or "_")   $2 = "nossl" -> do not add the 443 block
write_nginx_conf() {
    local sn="${1:-_}" nossl="$2" p x cn="" v6=0
    [[ -e /proc/net/if_inet6 ]] && v6=1
    [[ "$nossl" != "nossl" ]] && cn="$(cert_name 2>/dev/null)"
    rm -f /etc/nginx/sites-enabled/default
    [[ -f "$NGINX_CONF" ]] && cp -f "$NGINX_CONF" "$NGINX_CONF.prev"
    {
        echo "server {"
        echo "    listen 80;"
        [[ $v6 -eq 1 ]] && echo "    listen [::]:80;"
        for x in $NGINX_EXTRA_PORTS; do
            echo "    listen $x;"
            [[ $v6 -eq 1 ]] && echo "    listen [::]:$x;"
        done
        if [[ -n "$cn" ]]; then
            echo "    listen 443 ssl;"
            [[ $v6 -eq 1 ]] && echo "    listen [::]:443 ssl;"
            echo "    ssl_certificate /etc/letsencrypt/live/$cn/fullchain.pem;"
            echo "    ssl_certificate_key /etc/letsencrypt/live/$cn/privkey.pem;"
            echo "    ssl_protocols TLSv1.2 TLSv1.3;"
        fi
        echo "    server_name $sn;"
        # "/" : WebSocket upgrade -> SSH bridge (HTTP Injector / HTTP Custom payloads), else banner
        printf '    location / {\n        default_type text/plain;\n        if ($http_upgrade !~* "websocket") { return 200 "EYAD TECH\\n"; }\n        proxy_pass http://127.0.0.1:%s;\n        proxy_http_version 1.1;\n        proxy_set_header Upgrade $http_upgrade;\n        proxy_set_header Connection "upgrade";\n        proxy_set_header Host $host;\n        proxy_read_timeout 86400s;\n        proxy_send_timeout 86400s;\n        proxy_buffering off;\n    }\n' "$PORT_SSHWS"
        for p in "/vless:$PORT_VLESS" "/vmess:$PORT_VMESS" "/trojan:$PORT_TROJAN" "= /ssh-ws:$PORT_SSHWS" "= /ss:$PORT_SS"; do
            printf '    location %s {\n        proxy_pass http://127.0.0.1:%s;\n        proxy_http_version 1.1;\n        proxy_set_header Upgrade $http_upgrade;\n        proxy_set_header Connection "upgrade";\n        proxy_set_header Host $host;\n        proxy_set_header X-Real-IP $remote_addr;\n        proxy_read_timeout 86400s;\n        proxy_send_timeout 86400s;\n        proxy_buffering off;\n    }\n' "${p%%:*}" "${p##*:}"
        done
        echo "}"
    } > "$NGINX_CONF"
    if ! nginx -t; then
        if [[ -f "$NGINX_CONF.prev" ]]; then cp -f "$NGINX_CONF.prev" "$NGINX_CONF"; fi
        return 1
    fi
    systemctl enable nginx && systemctl restart nginx
}

setup_ssh_ws() {
    local sp
    sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
    cat > /usr/local/bin/eyad-ws-ssh.py <<'PYEOF'
#!/usr/bin/env python3
# EYAD TECH - SSH over WebSocket bridge (answers "101" then tunnels raw bytes to sshd)
import asyncio
LISTEN = ("127.0.0.1", __LPORT__)
SSH = ("127.0.0.1", __SSHPORT__)
RESP = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"

async def pipe(r, w):
    try:
        while True:
            d = await r.read(65536)
            if not d:
                break
            w.write(d)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass

async def handle(cr, cw):
    try:
        buf = b""
        while b"\r\n\r\n" not in buf:
            d = await asyncio.wait_for(cr.read(65536), 30)
            if not d or len(buf) > 65536:
                cw.close()
                return
            buf += d
        rest = buf.split(b"\r\n\r\n", 1)[1]
        sr, sw = await asyncio.open_connection(*SSH)
        cw.write(RESP)
        await cw.drain()
        if rest:
            sw.write(rest)
            await sw.drain()
        await asyncio.gather(pipe(cr, sw), pipe(sr, cw))
    except Exception:
        try:
            cw.close()
        except Exception:
            pass

async def main():
    srv = await asyncio.start_server(handle, *LISTEN)
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
PYEOF
    sed -i "s/__LPORT__/$PORT_SSHWS/; s/__SSHPORT__/$sp/" /usr/local/bin/eyad-ws-ssh.py
    chmod +x /usr/local/bin/eyad-ws-ssh.py
    cat > /etc/systemd/system/eyad-ws-ssh.service <<EOF
[Unit]
Description=EYAD TECH SSH WebSocket bridge
After=network.target

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/eyad-ws-ssh.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable eyad-ws-ssh && systemctl restart eyad-ws-ssh \
        && mkdir -p "$APP_DIR" && touch "$APP_DIR/.ssh_ws"
}

# re-write Nginx (routes + 443 block when a certificate exists)
refresh_nginx() {
    local names; names="$(domains_all 2>/dev/null | tr '\n' ' ')"; names="${names% }"
    write_nginx_conf "${names:-_}" || return 1
    if has_tls && ! ss -Htln "( sport = :443 )" 2>/dev/null | grep -q .; then
        certbot install --nginx --cert-name "$(cert_name)" --non-interactive || return 1
    fi
    return 0
}

upgrade_ssh_ws() {
    clear
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    echo -e "${G}        .:::::.  EYAD TECH UPDATE  .:::::.${N}"
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    : >> "$LOG_FILE"
    run_step "Installing SSH WebSocket bridge" setup_ssh_ws  || { sleep 3; return 1; }
    run_step "Opening ports (UFW)"             setup_firewall || true
    run_step "Updating Nginx (80/8080/443...)" refresh_nginx || { warn "Nginx update failed. Last log lines:"; tail -5 "$LOG_FILE"; sleep 4; return 1; }
    run_step "Installing V2 tools (limiter/stats/msg)" setup_v2_components || true
    run_step "Checking V2Ray / Trojan (Xray + Nginx)" xray_repair_core || warn "Repair reported a problem: menu -> 6 -> 12 -> 11 (details in $LOG_FILE)"
    echo "$SCRIPT_BUILD" > "$APP_DIR/.version"
    echo; ok "Update done: SSH + V2Ray/Trojan on 443 (TLS) and 80 / 8080 ..."
    sleep 2
}

setup_firewall() {
    local sp p
    sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
    ufw allow "${sp}/tcp"
    for p in 22 80 443 8080 10000 $NGINX_EXTRA_PORTS; do ufw allow "${p}/tcp"; done
    ufw --force enable
}

install_shortcut() {
    local tmp="/usr/local/bin/.menu.tmp"
    if [[ -f "$0" && "$0" != /dev/fd/* && "$0" != /proc/* ]]; then
        cp -f "$0" "$tmp" || return 1
    else
        curl -fsSL "$SCRIPT_URL" -o "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    # never install a truncated/broken file
    if ! bash -n "$tmp" 2>/dev/null; then rm -f "$tmp"; return 1; fi
    chmod +x "$tmp"; mv -f "$tmp" /usr/local/bin/menu
    echo '0 0 * * * root /usr/local/bin/menu --cleanup >/dev/null 2>&1' > /etc/cron.d/eyadtech
}

# shared: write Nginx (80) for <domain>, request cert (adds 443), save domain
issue_ssl() {
    local d="$1" email="$2" prev
    local -a mail_opt
    mail_opt=(--register-unsafely-without-email); [[ -n "$email" ]] && mail_opt=(-m "$email")
    prev="$(get_domain)"
    if write_nginx_conf "$d" nossl &&
       certbot --nginx -d "$d" --non-interactive --agree-tos --no-redirect "${mail_opt[@]}"; then
        echo "$d" > "$DOMAIN_FILE"
        write_nginx_conf "$d" || true      # normalise: explicit 443 block + all routes
        return 0
    fi
    if [[ -n "$prev" && -f "/etc/letsencrypt/live/$prev/fullchain.pem" ]]; then
        write_nginx_conf "$prev"
        certbot install --nginx --cert-name "$prev" --non-interactive
    fi
    return 1
}

pre_install_deps() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y && apt-get install -y curl dnsutils
}

ask_install_domain() {
    local d cur
    cur="$(get_domain)"
    while true; do
        echo
        echo -e "  ${W}A domain is required. Its A record must point to ${G}$(get_ip)${N}"
        if [[ -n "$cur" ]]; then
            read -rp "  Domain [$cur] : " d || { err "No input."; exit 1; }
            d="${d:-$cur}"
        else
            read -rp "  Domain (e.g. vpn.example.com) : " d || { err "No input."; exit 1; }
        fi
        d="${d,,}"; d="${d// /}"
        if check_domain_dns "$d"; then INSTALL_DOMAIN="$d"; break; fi
        echo; warn "Fix the DNS record then try again (Ctrl+C to cancel)."
    done
    read -rp "  Email for SSL notices (optional) : " INSTALL_EMAIL
    echo
}

full_install() {
    clear
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    echo -e "${G}        .:::::.  EYAD TECH INSTALLER  .:::::.${N}"
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    : > "$LOG_FILE"
    run_step "Preparing (curl, dig)" pre_install_deps || return 1
    ask_install_domain
    run_step "Updating system & installing packages" install_packages || return 1
    run_step "Installing Xray-core"                  install_xray     || return 1
    run_step "Configuring SSH (password login)"      configure_ssh    || return 1
    run_step "Installing SSH WebSocket bridge"       setup_ssh_ws     || return 1
    run_step "Writing Xray config"                   write_xray_config|| return 1
    run_step "Configuring firewall (UFW)"            setup_firewall   || return 1
    run_step "Installing V2 tools (limiter/stats/msg)" setup_v2_components || true
    if ! run_step "Nginx + SSL certificate" issue_ssl "$INSTALL_DOMAIN" "$INSTALL_EMAIL"; then
        warn "SSL step failed. Last log lines:"; tail -8 "$LOG_FILE"
        warn "Retry later: menu -> 6) Domain Setup (check ports 80/443 at your VPS provider)."
    fi
    if ! run_step "Installing 'menu' shortcut + cron" install_shortcut; then
        warn "Shortcut not installed (check SCRIPT_URL). You can still run this script directly."
    fi
    touch "$FLAG_FILE"; echo "$SCRIPT_BUILD" > "$APP_DIR/.version"
    echo
    ok "Installation finished. Type ${W}menu${N} any time to open the panel."
    sleep 2
}

# ============================================================================
#  UI
# ============================================================================
count_ssh() { awk -F: '$3>=1000 && $1!="nobody"{c++} END{print c+0}' /etc/passwd; }
count_xray() {
    [[ -f "$XRAY_CONF" ]] || { echo 0; return; }
    jq -r --arg t "$1" '[.inbounds[] | select(.tag==$t) | .settings.clients | length] | add // 0' "$XRAY_CONF" 2>/dev/null || echo 0
}

_row() { printf "  ${Y}│${N} ${R}%-11s${N}: ${G}%s${N}\n" "$1" "$2"; }

draw_header() {
    clear
    local os exp ram up dom
    load_server_info
    os="$(lsb_release -ds 2>/dev/null)"; [[ -z "$os" ]] && os="$(. /etc/os-release; echo "$PRETTY_NAME")"
    os="${os//\"/}"
    exp="$(chage -l root 2>/dev/null | awk -F': ' '/Account expires/{print $2}')"; [[ -z "$exp" ]] && exp="Unknown"
    ram="$(free -m | awk '/^Mem:/{printf "%s MB/%s MB", $3, $2}')"
    up="$(uptime -p | sed 's/^up //')"
    dom="$(get_domain)"; [[ -z "$dom" ]] && dom="Not Set"

    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    echo -e "${G}            .:::::.  EYAD TECH  .:::::.${N}"
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    echo
    echo -e "  ${Y}┌──────────────────────────────────────────${N}"
    _row "SYS OS"     "$os"
    _row "Expiration" "$exp"
    _row "RAM"        "$ram"
    _row "UP"         "$up"
    _row "ISP"        "$SERVER_ISP"
    _row "CITY"       "$SERVER_CITY"
    _row "IP"         "$SERVER_IP"
    _row "DOMAIN"     "$dom"
    _row "OWNER"      "$OWNER_NAME"
    echo -e "  ${Y}└──────────────────────────────────────────${N}"
    echo
    printf "        ${G}SSH: %s   VMESS: %s${N}\n" "$(count_ssh)" "$(count_xray vmess-ws)"
    printf "      ${G}VLESS: %s  TROJAN: %s  SHADWSK: %s${N}\n" "$(count_xray vless-ws)" "$(count_xray trojan-ws)" "$(count_xray ss-ws)"
    echo
}

draw_header_mini() {
    clear
    local dom; dom="$(get_domain)"; [[ -z "$dom" ]] && dom="Not Set"
    echo -e "${Y}  ────