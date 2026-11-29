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
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    echo -e "${G}            .:::::.  EYAD TECH  .:::::.${N}"
    echo -e "${Y}  ──────────────────────────────────────────────${N}"
    printf "  ${R}IP${N}: ${G}%s${N}   ${R}DOMAIN${N}: ${G}%s${N}\n" "$(get_ip)" "$dom"
}

# ============================================================================
#  LINKS
# ============================================================================
# make_link <proto> <secret> <name> <tls|none>
make_link() {
    local proto="$1" id="$2" name="$3" mode="$4" host port sec tlsq="" ui tlsflag=""
    host="$(get_host)"
    if [[ "$mode" == "tls" ]]; then port=443; sec=tls; tlsq="&sni=${host}"; tlsflag="tls"
    else port=80; sec=none; fi
    case "$proto" in
        vless)
            echo "vless://${id}@${host}:${port}?encryption=none&security=${sec}&type=ws&host=${host}&path=%2Fvless${tlsq}#${name}" ;;
        vmess)
            local json
            json="$(jq -nc --arg ps "$name" --arg add "$host" --arg port "$port" --arg id "$id" \
                    --arg host "$host" --arg tls "$tlsflag" --arg sni "${tlsflag:+$host}" \
                    '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$host,path:"/vmess",tls:$tls,sni:$sni}')"
            echo "vmess://$(printf '%s' "$json" | base64 -w0)" ;;
        trojan)
            echo "trojan://${id}@${host}:${port}?security=${sec}&type=ws&host=${host}&path=%2Ftrojan${tlsq}#${name}" ;;
        ss)
            ui="$(printf '%s:%s' "$SS_METHOD" "$id" | base64 -w0 | tr -d '=')"
            echo "ss://${ui}@${host}:${port}?type=ws&security=${sec}&host=${host}&path=%2Fss${tlsq}#${name}" ;;
    esac
}

print_links() {
    local proto="$1" id="$2" name="$3"
    echo
    if has_tls; then
        echo -e "${Y}TLS (443) - RECOMMENDED:${N}"
        echo -e "${G}$(make_link "$proto" "$id" "$name" tls)${N}"
        echo
    else
        warn "No SSL certificate yet -> no TLS (443) link."
        warn "Fix: menu -> 6 EYAD TECH -> 6 DOMAIN & SSL -> 1 Set main domain + SSL"
    fi
    if [[ "$proto" == "trojan" ]]; then
        has_tls || warn "Trojan only works with TLS, so no port-80 link is generated."
        return
    fi
    echo -e "${Y}Non-TLS (80) - backup only:${N}"
    echo -e "${G}$(make_link "$proto" "$id" "$name" none)${N}"
}

# ============================================================================
#  XRAY USER MANAGEMENT (generic for vless / vmess / trojan / ss)
# ============================================================================
xray_edit() {   # xray_edit <jq args...> <filter>
    local tmp
    tmp="$(mktemp "$XRAY_CONF.XXXXXX")" || return 1
    if jq "$@" "$XRAY_CONF" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        chmod 644 "$tmp"
        cp -f "$XRAY_CONF" "$XRAY_CONF.bak"
        mv -f "$tmp" "$XRAY_CONF"
    else
        rm -f "$tmp"; return 1
    fi
}

restart_xray() {
    systemctl restart xray
    sleep 1
    if ! systemctl is-active --quiet xray; then
        err "Xray failed to start - restoring previous config."
        [[ -f "$XRAY_CONF.bak" ]] && cp -f "$XRAY_CONF.bak" "$XRAY_CONF" && systemctl restart xray
        return 1
    fi
}

xray_user_exists() {  # tag email
    jq -e --arg t "$1" --arg e "$2" '.inbounds[] | select(.tag==$t) | .settings.clients[] | select(.email==$e)' "$XRAY_CONF" >/dev/null 2>&1
}

xray_get_secret() {   # tag email
    jq -r --arg t "$1" --arg e "$2" '.inbounds[] | select(.tag==$t) | .settings.clients[] | select(.email==$e) | (.id // .password)' "$XRAY_CONF" 2>/dev/null
}

xray_remove_core() {  # proto name   (no restart)
    local proto="$1" name="$2" tag="${1}-ws"
    xray_edit --arg t "$tag" --arg e "${name}@${proto}" \
        '(.inbounds[] | select(.tag==$t) | .settings.clients) |= map(select(.email != $e))' || return 1
    sed -i "/^${proto}|${name}|/d" "$DB_FILE" "$SUSP_DB" 2>/dev/null
}

xray_create() {   # proto label
    local proto="$1" label="$2" tag="${1}-ws" name days exp id email client
    draw_header_mini; echo -e "\n${W}  Create $label user${N}\n"
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name (3-32 chars: letters, numbers, _ -)"; pause; return; }
    email="${name}@${proto}"
    xray_user_exists "$tag" "$email" && { err "User already exists."; pause; return; }
    read -rp "  Days valid [30] : " days; days="${days:-30}"
    [[ "$days" =~ ^[0-9]+$ ]] || { err "Days must be a number."; pause; return; }
    exp="$(date -d "+${days} days" +%F)"

    case "$proto" in
        vless)  id="$(cat /proc/sys/kernel/random/uuid)"
                client="$(jq -nc --arg id "$id" --arg e "$email" '{id:$id,email:$e}')" ;;
        vmess)  id="$(cat /proc/sys/kernel/random/uuid)"
                client="$(jq -nc --arg id "$id" --arg e "$email" '{id:$id,alterId:0,email:$e}')" ;;
        trojan) id="$(cat /proc/sys/kernel/random/uuid | tr -d '-')"
                client="$(jq -nc --arg id "$id" --arg e "$email" '{password:$id,email:$e}')" ;;
        ss)     id="$(cat /proc/sys/kernel/random/uuid | tr -d '-')"
                client="$(jq -nc --arg id "$id" --arg e "$email" --arg m "$SS_METHOD" '{method:$m,password:$id,email:$e}')" ;;
    esac

    xray_edit --arg t "$tag" --argjson c "$client" \
        '(.inbounds[] | select(.tag==$t) | .settings.clients) += [$c]' \
        || { err "Failed to edit Xray config."; pause; return; }
    restart_xray || { pause; return; }
    mkdir -p "$APP_DIR"; echo "${proto}|${name}|${exp}" >> "$DB_FILE"

    echo
    ok "$label user created"
    echo -e "  ${Y}Username :${N} $name"
    echo -e "  ${Y}Secret   :${N} $id"
    echo -e "  ${Y}Expires  :${N} $exp"
    print_links "$proto" "$id" "$name"
    pause
}

xray_delete() {   # proto label
    local proto="$1" label="$2" tag="${1}-ws" name
    draw_header_mini; echo -e "\n${W}  Delete $label user${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username to delete : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    if ! xray_user_exists "$tag" "${name}@${proto}"; then
        if grep -q "^${proto}|${name}|" "$SUSP_DB" 2>/dev/null; then
            confirm "'$name' is suspended. Delete it?" || { pause; return; }
            sed -i "/^${proto}|${name}|/d" "$SUSP_DB" "$DB_FILE"; ok "User '$name' deleted."; pause; return
        fi
        err "User not found."; pause; return
    fi
    xray_remove_core "$proto" "$name" && restart_xray && ok "User '$name' deleted." || err "Delete failed."
    pause
}

xray_list_inline() {  # proto
    local proto="$1" tag="${1}-ws" email name exp n=0
    echo -e "  ${W}#   Username                 Expires${N}"
    while read -r email; do
        [[ -z "$email" ]] && continue
        name="${email%@*}"
        exp="$(grep -F "${proto}|${name}|" "$DB_FILE" 2>/dev/null | head -1 | cut -d'|' -f3)"
        n=$((n+1)); printf "  ${G}%-3s %-24s %s${N}\n" "$n" "$name" "${exp:--}"
    done < <(jq -r --arg t "$tag" '.inbounds[] | select(.tag==$t) | .settings.clients[].email' "$XRAY_CONF" 2>/dev/null)
    [[ $n -eq 0 ]] && echo -e "  ${Y}(no users)${N}"
    echo
}

xray_list() {
    draw_header_mini; echo -e "\n${W}  $2 users${N}\n"
    xray_list_inline "$1"; pause
}

xray_show() {
    local proto="$1" tag="${1}-ws" name id
    draw_header_mini; echo -e "\n${W}  Show $2 link${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    id="$(xray_get_secret "$tag" "${name}@${proto}")"
    [[ -z "$id" ]] && { err "User not found."; pause; return; }
    echo -e "  ${Y}Secret :${N} $id"
    print_links "$proto" "$id" "$name"
    pause
}


cleanup_expired() {
    [[ -f "$DB_FILE" && -f "$XRAY_CONF" ]] || return 0
    local today p n e changed=0
    today="$(date +%F)"
    while IFS='|' read -r p n e; do
        [[ -z "$p" ]] && continue
        if [[ "$e" < "$today" ]]; then
            xray_remove_core "$p" "$n" && changed=1
        fi
    done < <(cat "$DB_FILE")
    [[ $changed -eq 1 ]] && restart_xray
    return 0
}

# ============================================================================
#  SSH MANAGER
# ============================================================================

ssh_conn_info() {
    local port host; host="$(get_host)"
    port="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; port="${port:-22}"
    echo
    echo -e "  ${Y}Host     :${N} $host"
    echo -e "  ${Y}Ports    :${N} ${port} (direct SSH) | 80 (WS) | 443 (TLS+WS)"
    echo
    echo -e "  ${W}Payload (HTTP Injector / HTTP Custom):${N}"
    echo -e "  ${G}GET / HTTP/1.1[crlf]Host: ${host}[crlf]Upgrade: websocket[crlf][crlf]${N}"
    echo -e "  ${Y}or with a path:${N} ${G}GET /ssh-ws HTTP/1.1[crlf]Host: ${host}[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]${N}"
    echo
    echo -e "  ${Y}Port 80 :${N} SSH + payload (no TLS)"
    echo -e "  ${Y}Also no-TLS:${N} 8080, 8880, 2052, 2082, 2086, 2095 (for Cloudflare-proxied hosts)"
    if has_tls; then
        echo -e "  ${Y}Port 443:${N} SSH + payload + SSL/TLS on, SNI = ${host}"
    else
        warn "Port 443 needs a domain with SSL: menu -> 6) Domain Setup"
    fi
}




# ============================================================================
#  DOMAIN + SSL
# ============================================================================
domain_setup() {
    local d email
    draw_header_mini; echo -e "
${W}  Domain Setup (Nginx + Let's Encrypt)${N}
"
    read -rp "  Domain (e.g. vpn.example.com) : " d
    d="${d,,}"; d="${d// /}"
    check_domain_dns "$d" || { pause; return; }
    read -rp "  Email for SSL notices (optional) : " email
    info "Updating Nginx and requesting certificate (may take a minute)..."
    if issue_ssl "$d" "$email" >>"$LOG_FILE" 2>&1; then
        echo; ok "SSL installed for $d  (auto-renew is handled by certbot)"
    else
        err "Certificate request failed. Last log lines:"; tail -8 "$LOG_FILE"
        warn "Make sure ports 80 and 443 are open in your VPS provider's firewall."
    fi
    pause
}

# ============================================================================
#  MAIN MENU
# ============================================================================
main_menu() {
    local c
    while true; do
        draw_header
        echo -e "  ${Y}┌──────────────────────────────────────────${N}"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}
" "1.SSH MANAGER"   "4.TROJAN MANAGER"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}
" "2.VMESS MANAGER" "5.SHDWSK MANAGER"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}
" "3.VLESS MANAGER" "6.EYAD TECH"
        printf "  ${Y}│${N} ${R}%-20s${N}
" "0.EXIT"
        echo -e "  ${Y}└──────────────────────────────────────────${N}"
        echo -e "        ${W}SCRIPT VERSION${N} ${G}${SCRIPT_VERSION}${N}"
        echo -e "     ${M}━━━━${C}━━━━${W}━━━━${B}━━━━${R}━━━━${Y}━━━━${G}━━━${N}"
        echo
        read -rp "$(echo -e "  ${G}Select From Options [ 0 - 6 ] : ${N}")" c
        case "$c" in
            1) ssh_menu ;;
            2) xray_menu vmess  "VMess" ;;
            3) xray_menu vless  "VLESS" ;;
            4) xray_menu trojan "Trojan" ;;
            5) xray_menu ss     "Shadowsocks" ;;
            6) eyad_menu ;;
            0) clear; exit 0 ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

main() {
    check_root
    if [[ "$1" == "--cleanup" ]]; then cleanup_expired; exit 0; fi
    if [[ "$1" == "--backup"  ]]; then create_backup full && exit 0; exit 1; fi
    if [[ "$1" == "--selftest" ]]; then selftest_run; exit $?; fi
    check_os
    mkdir -p "$APP_DIR"; touch "$DB_FILE"
    if [[ ! -f "$FLAG_FILE" ]]; then
        full_install || { err "Installation failed. Check $LOG_FILE"; exit 1; }
    else
        if [[ "$0" != /usr/local/bin/menu ]]; then
            install_shortcut >/dev/null 2>&1    # refresh 'menu' with this (latest) version
        fi
        [[ "$(cat "$APP_DIR/.version" 2>/dev/null)" == "$SCRIPT_BUILD" ]] || upgrade_ssh_ws
    fi
    main_menu
}

# ============================================================================
#  V2 MODULE A : helpers + SSH tools + Xray tools
# ============================================================================
EXPORT_DIR="/root/eyad-exports"
BACKUP_DIR="/root/eyad-backups"
MSG_DIR="$APP_DIR/messages"
LIMIT_DB="$APP_DIR/ssh_limits.db"          # user|max_connections
SUSP_DB="$APP_DIR/suspended.db"            # proto|name|client-json   (secrets: chmod 600)
XRAY_API="127.0.0.1:10085"
BANNER_CONF="/etc/ssh/sshd_config.d/99-eyadtech-banner.conf"

confirm() {
    local a
    read -rp "$(echo -e "  ${Y}$1 [y/N]: ${N}")" a
    [[ "${a,,}" == "y" || "${a,,}" == "yes" ]]
}

ensure_pkg() {   # ensure_pkg <package> [command]
    local pkg="$1" cmd="${2:-$1}"
    command -v "$cmd" >/dev/null 2>&1 && return 0
    info "Installing $pkg ..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" >>"$LOG_FILE" 2>&1 \
        && command -v "$cmd" >/dev/null 2>&1
}

ask_num() {      # ask_num "prompt" default min max  ->  NUM
    local v
    read -rp "  $1 [$2] : " v; v="${v:-$2}"
    if [[ "$v" =~ ^[0-9]+$ ]] && (( v >= $3 && v <= $4 )); then NUM="$v"; return 0; fi
    err "Enter a number between $3 and $4."; return 1
}

rand_pass() { tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-10; }
mb() { awk -v b="${1:-0}" 'BEGIN{printf "%.1f MB", b/1048576}'; }

save_export() {  # save_export <file> <text>   (root-only file, never logged)
    mkdir -p "$EXPORT_DIR"; chmod 700 "$EXPORT_DIR"
    ( umask 077; printf '%s\n' "$2" > "$1" ); chmod 600 "$1"
}

read_multiline() {   # -> REPLY_TEXT   (UTF-8: Arabic / English / emoji)
    local line
    REPLY_TEXT=""
    echo -e "  ${Y}Type the message. Finish with a line containing only: END${N}"
    while IFS= read -r line; do
        [[ "$line" == "END" ]] && break
        REPLY_TEXT+="$line"$'\n'
    done
}

# ---------------------------------------------------------------------------
#  SSH helpers
# ---------------------------------------------------------------------------
ssh_users() { awk -F: '$3>=1000 && $1!="nobody"{print $1}' /etc/passwd; }

ssh_is_managed() {   # tunnel-only account (never an admin / login user)
    local u="$1" uid sh
    uid="$(id -u "$u" 2>/dev/null)" || return 1
    [[ "$uid" -ge 1000 && "$u" != "nobody" ]] || return 1
    sh="$(getent passwd "$u" | cut -d: -f7)"
    [[ "$sh" == "/bin/false" || "$sh" == "/usr/sbin/nologin" ]] || return 1
    id -nG "$u" | tr ' ' '\n' | grep -qxE 'sudo|admin|root' && return 1
    return 0
}

ssh_exp_days() { getent shadow "$1" 2>/dev/null | cut -d: -f8; }
ssh_exp_text() {
    local d; d="$(ssh_exp_days "$1")"
    if [[ -z "$d" || "$d" == "-1" ]]; then echo "never"; else date -u -d "@$((d*86400))" +%F; fi
}
ssh_is_expired() {
    local d t; d="$(ssh_exp_days "$1")"
    [[ -z "$d" || "$d" == "-1" ]] && return 1
    t=$(( $(date +%s) / 86400 ))
    (( d < t ))
}
ssh_online() { local c; c="$(pgrep -fc "^sshd: ${1}(@.*)?\$" 2>/dev/null)"; echo "${c:-0}"; }

ssh_limit_get() { awk -F'|' -v u="$1" '$1==u{print $2; exit}' "$LIMIT_DB" 2>/dev/null; }
ssh_limit_set() {    # user n   (0 = no limit)
    mkdir -p "$APP_DIR"; touch "$LIMIT_DB"
    sed -i "/^${1}|/d" "$LIMIT_DB"
    [[ "$2" -gt 0 ]] && echo "${1}|${2}" >> "$LIMIT_DB"
    return 0
}

ssh_table() {        # ssh_table <all|active|expired|online> [search]
    local mode="$1" q="${2,,}" u n=0 st on lim mark
    printf "  ${W}%-3s %-16s %-11s %-8s %-3s %s${N}\n" "#" "Username" "Expires" "Status" "On" "Lim"
    while read -r u; do
        [[ -z "$u" ]] && continue
        [[ -n "$q" && "${u,,}" != *"$q"* ]] && continue
        if ssh_is_expired "$u"; then st="expired"; else st="active"; fi
        on="$(ssh_online "$u")"
        case "$mode" in
            active)  [[ "$st" == "active"  ]] || continue ;;
            expired) [[ "$st" == "expired" ]] || continue ;;
            online)  [[ "$on" -gt 0 ]] || continue ;;
        esac
        lim="$(ssh_limit_get "$u")"; mark=""; ssh_is_managed "$u" || mark="*"
        n=$((n+1))
        printf "  ${G}%-3s %-16s %-11s %-8s %-3s %s${N}\n" "$n" "${u}${mark}" "$(ssh_exp_text "$u")" "$st" "$on" "${lim:--}"
    done < <(ssh_users)
    [[ $n -eq 0 ]] && echo -e "  ${Y}(none)${N}"
    echo -e "  ${Y}* = protected account (not managed by this script)${N}"
}
ssh_list_inline() { ssh_table all; echo; }

ssh_add_user() {     # user pass days limit
    local u="$1" p="$2" days="$3" lim="$4" exp
    exp="$(date -d "+${days} days" +%F)"
    useradd -M -s /bin/false "$u" || return 1
    echo "${u}:${p}" | chpasswd || { userdel "$u" 2>/dev/null; return 1; }
    chage -E "$exp" "$u"
    ssh_limit_set "$u" "$lim"
}

ssh_create() {
    local u p days lim
    draw_header_mini; echo -e "\n${W}  Create SSH user${N}\n"
    read -rp "  Username : " u
    valid_name "$u" || { err "Invalid name (3-32 chars: letters, numbers, _ -)"; pause; return; }
    id "$u" &>/dev/null && { err "User already exists on the system."; pause; return; }
    read -rp "  Password (empty = random) : " p
    [[ -z "$p" ]] && p="$(rand_pass)"
    ask_num "Days valid" 30 1 3650 || { pause; return; }; days="$NUM"
    ask_num "Max simultaneous connections (0 = unlimited)" 0 0 100 || { pause; return; }; lim="$NUM"
    ssh_add_user "$u" "$p" "$days" "$lim" || { err "Failed to create user."; pause; return; }
    echo; ok "SSH user created"
    echo -e "  ${Y}Username :${N} $u"
    echo -e "  ${Y}Password :${N} $p"
    echo -e "  ${Y}Expires  :${N} $(ssh_exp_text "$u")"
    echo -e "  ${Y}Max conn :${N} $([[ $lim -gt 0 ]] && echo "$lim" || echo unlimited)"
    ssh_conn_info
    pause
}

ssh_bulk() {
    local prefix cnt days lim i u p out="" f
    draw_header_mini; echo -e "\n${W}  Bulk create SSH users${N}\n"
    read -rp "  Username prefix (e.g. eyad) : " prefix
    valid_name "${prefix}01" || { err "Invalid prefix."; pause; return; }
    ask_num "How many accounts" 5 1 100 || { pause; return; }; cnt="$NUM"
    ask_num "Days valid" 30 1 3650 || { pause; return; }; days="$NUM"
    ask_num "Connection limit (0 = unlimited)" 0 0 100 || { pause; return; }; lim="$NUM"
    confirm "Create $cnt accounts (${prefix}01 ...)?" || { warn "Cancelled."; pause; return; }
    for ((i=1; i<=cnt; i++)); do
        u="$(printf '%s%02d' "$prefix" "$i")"
        if id "$u" &>/dev/null; then warn "skip $u (exists)"; continue; fi
        p="$(rand_pass)"
        if ssh_add_user "$u" "$p" "$days" "$lim"; then
            out+="${u} | ${p} | $(ssh_exp_text "$u")"$'\n'
        else
            err "failed: $u"
        fi
    done
    echo; echo -e "  ${W}Username | Password | Expires${N}"; echo -e "${G}${out}${N}"
    if [[ -n "$out" ]] && confirm "Save to a file (root-only, chmod 600)?"; then
        f="$EXPORT_DIR/ssh-bulk-$(date +%F-%H%M).txt"
        save_export "$f" "Host: $(get_host)  Ports: 80 / 443 / 22"$'\n'"$out"
        ok "Saved: $f"
    fi
    pause
}

ssh_delete() {
    local u
    draw_header_mini; echo -e "\n${W}  Delete SSH user${N}\n"
    ssh_list_inline
    read -rp "  Username to delete : " u
    valid_name "$u" || { err "Invalid name."; pause; return; }
    ssh_is_managed "$u" || { err "User not found or protected."; pause; return; }
    confirm "Delete '$u' permanently?" || { warn "Cancelled."; pause; return; }
    pkill -KILL -u "$u" 2>/dev/null
    if userdel -f "$u"; then
        ssh_limit_set "$u" 0
        declare -F msg_user_remove >/dev/null && msg_user_remove "$u"
        ok "User '$u' deleted."
    else
        err "userdel failed."
    fi
    pause
}

ssh_edit() {
    local u c p
    draw_header_mini; echo -e "\n${W}  Edit SSH user${N}\n"
    ssh_list_inline
    read -rp "  Username : " u
    if ! { valid_name "$u" && ssh_is_managed "$u"; }; then err "User not found or protected."; pause; return; fi
    echo -e "  ${G}1)${N} Change password       ${G}2)${N} Set expiry (days from today)"
    echo -e "  ${G}3)${N} Connection limit      ${G}4)${N} Lock / Unlock"
    read -rp "  Select: " c
    case "$c" in
        1) read -rp "  New password (empty = random) : " p; [[ -z "$p" ]] && p="$(rand_pass)"
           if echo "${u}:${p}" | chpasswd; then ok "Password changed."; echo -e "  ${Y}New password:${N} $p"; else err "Failed."; fi ;;
        2) ask_num "Days from today" 30 1 3650 || { pause; return; }
           chage -E "$(date -d "+${NUM} days" +%F)" "$u" && ok "Expires: $(ssh_exp_text "$u")" ;;
        3) ask_num "Max connections (0 = unlimited)" 0 0 100 || { pause; return; }
           ssh_limit_set "$u" "$NUM" && ok "Limit saved (enforced every ~20s)." ;;
        4) if passwd -S "$u" 2>/dev/null | awk '{print $2}' | grep -q '^L'; then
               usermod -U "$u" && ok "Account unlocked."
           else
               usermod -L "$u" && pkill -KILL -u "$u" 2>/dev/null; ok "Account locked."
           fi ;;
        *) warn "Invalid option" ;;
    esac
    pause
}

ssh_renew() {
    local u d t base
    draw_header_mini; echo -e "\n${W}  Renew SSH user${N}\n"
    ssh_list_inline
    read -rp "  Username : " u
    if ! { valid_name "$u" && ssh_is_managed "$u"; }; then err "User not found or protected."; pause; return; fi
    ask_num "Add days" 30 1 3650 || { pause; return; }
    d="$(ssh_exp_days "$u")"; t=$(( $(date +%s) / 86400 ))
    if [[ -z "$d" || "$d" == "-1" || "$d" -lt "$t" ]]; then base="$t"; else base="$d"; fi
    chage -E "$(date -u -d "@$(( (base + NUM) * 86400 ))" +%F)" "$u" && ok "New expiry: $(ssh_exp_text "$u")"
    pause
}

ssh_search() {
    local q
    draw_header_mini; echo -e "\n${W}  Search SSH user${N}\n"
    read -rp "  Username (or part of it) : " q
    echo; ssh_table all "$q"; pause
}

ssh_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  SSH Manager${N}\n"
        echo -e "  ${G} 1)${N} Create user          ${G} 2)${N} Bulk create"
        echo -e "  ${G} 3)${N} Delete user          ${G} 4)${N} Edit user"
        echo -e "  ${G} 5)${N} Renew user           ${G} 6)${N} List all"
        echo -e "  ${G} 7)${N} Active               ${G} 8)${N} Expired"
        echo -e "  ${G} 9)${N} Online now           ${G}10)${N} Search"
        echo -e "  ${G}11)${N} Connection info / payload"
        echo -e "  ${R} 0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) ssh_create ;;
            2) ssh_bulk ;;
            3) ssh_delete ;;
            4) ssh_edit ;;
            5) ssh_renew ;;
            6) draw_header_mini; echo -e "\n${W}  All SSH users${N}\n"; ssh_table all; pause ;;
            7) draw_header_mini; echo -e "\n${W}  Active SSH users${N}\n"; ssh_table active; pause ;;
            8) draw_header_mini; echo -e "\n${W}  Expired SSH users${N}\n"; ssh_table expired; pause ;;
            9) draw_header_mini; echo -e "\n${W}  Online now${N}\n"; ssh_table online; pause ;;
            10) ssh_search ;;
            11) draw_header_mini; echo -e "\n${W}  SSH connection info${N}"; ssh_conn_info; pause ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# connection limiter: kills the oldest extra SSH connections (checks every 20s)
setup_ssh_limiter() {
    cat > /usr/local/bin/eyad-limiter.sh <<'LIMEOF'
#!/bin/bash
# EYAD TECH - enforce max simultaneous SSH connections per user
DB=/etc/eyadtech/ssh_limits.db
while true; do
    if [[ -s "$DB" ]]; then
        while IFS='|' read -r u n; do
            [[ -n "$u" && "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]] || continue
            # unprivileged sshd processes of this user, newest first
            ps -eo pid=,etimes=,args= \
              | awk -v u="$u" '$3=="sshd:" && $5!="[priv]" && ($4==u || index($4,u"@")==1) {print $2, $1}' \
              | sort -n | tail -n +$((n+1)) \
              | while read -r _ pid; do kill "$pid" 2>/dev/null; done
        done < "$DB"
    fi
    sleep 20
done
LIMEOF
    chmod +x /usr/local/bin/eyad-limiter.sh
    cat > /etc/systemd/system/eyad-limiter.service <<'EOF'
[Unit]
Description=EYAD TECH SSH connection limiter
After=network.target ssh.service

[Service]
ExecStart=/usr/local/bin/eyad-limiter.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable eyad-limiter && systemctl restart eyad-limiter
}

# ---------------------------------------------------------------------------
#  Xray helpers (VMess / VLESS / Trojan / Shadowsocks)
# ---------------------------------------------------------------------------
xray_stats_enabled() { jq -e '.api' "$XRAY_CONF" >/dev/null 2>&1; }

xray_enable_stats() {    # idempotent: per-user traffic counters
    [[ -f "$XRAY_CONF" ]] || return 1
    xray_stats_enabled && return 0
    xray_edit '
      .stats = {} |
      .api = {"tag":"api","services":["StatsService"]} |
      .policy = ((.policy // {}) | .levels = ((.levels // {}) | .["0"] = (((.["0"]) // {}) + {"statsUserUplink":true,"statsUserDownlink":true}))) |
      .inbounds += [{"tag":"api","listen":"127.0.0.1","port":10085,"protocol":"dokodemo-door","settings":{"address":"127.0.0.1"}}] |
      .routing = ((.routing // {}) | .rules = ((.rules // []) + [{"type":"field","inboundTag":["api"],"outboundTag":"api"}]))
    ' || return 1
    restart_xray
}

xray_status_list() {   # proto label mode(all|active|expired|suspended)
    local proto="$1" mode="$3" today n=0 p name exp st
    today="$(date +%F)"
    printf "  ${W}%-3s %-18s %-11s %s${N}\n" "#" "Username" "Expires" "State"
    while IFS='|' read -r p name exp; do
        [[ "$p" == "$proto" ]] || continue
        if grep -q "^${proto}|${name}|" "$SUSP_DB" 2>/dev/null; then st="suspended"
        elif [[ "$exp" < "$today" ]]; then st="expired"
        else st="active"; fi
        [[ "$mode" == "all" || "$st" == "$mode" ]] || continue
        n=$((n+1)); printf "  ${G}%-3s %-18s %-11s %s${N}\n" "$n" "$name" "$exp" "$st"
    done < "$DB_FILE"
    [[ $n -eq 0 ]] && echo -e "  ${Y}(none)${N}"
    echo
}

xray_account_text() {  # proto secret name
    local proto="$1" id="$2" name="$3"
    echo "EYAD TECH - ${proto^^} account"
    echo "Username : $name"
    echo "Secret   : $id"
    echo "Host     : $(get_host)"
    if has_tls; then echo; echo "TLS (443) - recommended:"; make_link "$proto" "$id" "$name" tls
    else echo; echo "No SSL certificate yet - set a domain first (DOMAIN & SSL)."; fi
    if [[ "$proto" != "trojan" ]]; then echo; echo "Non-TLS (80) - backup:"; make_link "$proto" "$id" "$name" none; fi
    if [[ -s "$MSG_DIR/proto_${proto}.txt" ]]; then echo; cat "$MSG_DIR/proto_${proto}.txt"; fi
}

xray_conn_info() {   # proto label
    local proto="$1" path host
    case "$proto" in vless) path=/vless ;; vmess) path=/vmess ;; trojan) path=/trojan ;; ss) path=/ss ;; esac
    host="$(get_host)"
    draw_header_mini; echo -e "\n${W}  $2 connection settings${N}\n"
    echo -e "  ${Y}Address   :${N} $host"
    echo -e "  ${Y}Port TLS  :${N} 443 $(has_tls || echo '(needs SSL)')"
    if [[ "$proto" == "trojan" ]]; then echo -e "  ${Y}Port plain:${N} not supported (Trojan needs TLS)"
    else echo -e "  ${Y}Port plain:${N} 80, 8080, 8880, 2052, 2082, 2086, 2095 (backup)"; fi
    echo -e "  ${Y}Network   :${N} ws"
    echo -e "  ${Y}Path      :${N} $path"
    echo -e "  ${Y}Host/SNI  :${N} $host"
    [[ "$proto" == "ss" ]] && echo -e "  ${Y}Method    :${N} $SS_METHOD"
    [[ "$proto" == "vmess" ]] && echo -e "  ${Y}AlterId   :${N} 0   ${Y}Security:${N} auto"
    [[ "$proto" == "vless" ]] && echo -e "  ${Y}Encryption:${N} none"
    pause
}

xray_edit_user() {   # proto label
    local proto="$1" label="$2" tag="${1}-ws" name email c today cur base exp id
    draw_header_mini; echo -e "\n${W}  Edit $label user${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    email="${name}@${proto}"
    xray_user_exists "$tag" "$email" || { err "User not found (resume it first if suspended)."; pause; return; }
    echo -e "  ${G}1)${N} Extend validity (add days)   ${G}2)${N} Regenerate secret"
    read -rp "  Select: " c
    case "$c" in
        1) ask_num "Add days" 30 1 3650 || { pause; return; }
           today="$(date +%F)"
           cur="$(grep "^${proto}|${name}|" "$DB_FILE" 2>/dev/null | head -1 | cut -d'|' -f3)"
           if [[ -z "$cur" || "$cur" < "$today" ]]; then base="$today"; else base="$cur"; fi
           exp="$(date -d "$base +${NUM} days" +%F)"
           sed -i "/^${proto}|${name}|/d" "$DB_FILE"; echo "${proto}|${name}|${exp}" >> "$DB_FILE"
           ok "New expiry: $exp" ;;
        2) case "$proto" in
               vless|vmess) id="$(cat /proc/sys/kernel/random/uuid)" ;;
               *)           id="$(tr -d '-' < /proc/sys/kernel/random/uuid)" ;;
           esac
           if xray_edit --arg t "$tag" --arg e "$email" --arg id "$id" \
                '(.inbounds[] | select(.tag==$t) | .settings.clients[] | select(.email==$e)) |= (if has("id") then .id=$id else .password=$id end)' \
              && restart_xray; then
               ok "Secret regenerated (old links stop working)."; print_links "$proto" "$id" "$name"
           else err "Failed."; fi ;;
        *) warn "Invalid option" ;;
    esac
    pause
}

xray_suspend() {     # proto label  (toggle suspend / resume)
    local proto="$1" label="$2" tag="${1}-ws" name email client
    draw_header_mini; echo -e "\n${W}  Suspend / Resume $label user${N}\n"
    xray_status_list "$proto" "$label" all
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    email="${name}@${proto}"
    touch "$SUSP_DB"; chmod 600 "$SUSP_DB"
    if xray_user_exists "$tag" "$email"; then
        client="$(jq -c --arg t "$tag" --arg e "$email" '.inbounds[] | select(.tag==$t) | .settings.clients[] | select(.email==$e)' "$XRAY_CONF")"
        echo "${proto}|${name}|${client}" >> "$SUSP_DB"
        if xray_edit --arg t "$tag" --arg e "$email" '(.inbounds[] | select(.tag==$t) | .settings.clients) |= map(select(.email != $e))' && restart_xray; then
            ok "User suspended (connections stop; data kept)."
        else
            sed -i "/^${proto}|${name}|/d" "$SUSP_DB"; err "Failed."
        fi
    elif grep -q "^${proto}|${name}|" "$SUSP_DB" 2>/dev/null; then
        client="$(grep "^${proto}|${name}|" "$SUSP_DB" | head -1 | cut -d'|' -f3-)"
        if xray_edit --arg t "$tag" --argjson c "$client" '(.inbounds[] | select(.tag==$t) | .settings.clients) += [$c]' && restart_xray; then
            sed -i "/^${proto}|${name}|/d" "$SUSP_DB"; ok "User resumed."
        else err "Failed."; fi
    else
        err "User not found."
    fi
    pause
}

xray_traffic() {     # proto label
    local proto="$1" tag="${1}-ws" raw email up dn tu=0 td=0
    draw_header_mini; echo -e "\n${W}  $2 traffic usage${N}\n"
    if ! xray_stats_enabled; then
        warn "Traffic stats are not enabled yet."
        confirm "Enable now (restarts Xray)?" && xray_enable_stats || { pause; return; }
    fi
    raw="$(/usr/local/bin/xray api statsquery -s "$XRAY_API" -pattern "user>>>" 2>/dev/null)"
    if [[ -z "$raw" ]]; then err "Could not read stats from Xray (is it running?)."; pause; return; fi
    printf "  ${W}%-18s %12s %12s${N}\n" "User" "Upload" "Download"
    while read -r email; do
        [[ -z "$email" ]] && continue
        up="$(jq -r --arg n "user>>>${email}>>>traffic>>>uplink"   '[.stat[]? | select(.name==$n) | (.value // 0 | tonumber)] | add // 0' <<<"$raw")"
        dn="$(jq -r --arg n "user>>>${email}>>>traffic>>>downlink" '[.stat[]? | select(.name==$n) | (.value // 0 | tonumber)] | add // 0' <<<"$raw")"
        tu=$((tu+up)); td=$((td+dn))
        printf "  ${G}%-18s %12s %12s${N}\n" "${email%@*}" "$(mb "$up")" "$(mb "$dn")"
    done < <(jq -r --arg t "$tag" '.inbounds[] | select(.tag==$t) | .settings.clients[].email' "$XRAY_CONF")
    printf "  ${W}%-18s %12s %12s${N}\n" "TOTAL" "$(mb "$tu")" "$(mb "$td")"
    echo
    confirm "Reset all counters?" && /usr/local/bin/xray api statsquery -s "$XRAY_API" -pattern "user>>>" -reset >/dev/null 2>&1 && ok "Counters reset."
    pause
}

xray_export_account() {   # proto label
    local proto="$1" tag="${1}-ws" name id txt f link
    draw_header_mini; echo -e "\n${W}  Export $2 account${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    id="$(xray_get_secret "$tag" "${name}@${proto}")"
    [[ -z "$id" ]] && { err "User not found."; pause; return; }
    txt="$(xray_account_text "$proto" "$id" "$name")"
    f="$EXPORT_DIR/${proto}-${name}-$(date +%F).txt"
    save_export "$f" "$txt"
    echo; echo -e "${G}${txt}${N}"; echo; ok "Saved: $f  (root-only)"
    if confirm "Show QR code?"; then
        link=""
        if has_tls; then link="$(make_link "$proto" "$id" "$name" tls)"
        elif [[ "$proto" != "trojan" ]]; then link="$(make_link "$proto" "$id" "$name" none)"; fi
        if [[ -z "$link" ]]; then warn "No usable link (Trojan needs SSL)."
        elif ensure_pkg qrencode; then qrencode -t ansiutf8 "$link"; else warn "qrencode not available."; fi
    fi
    pause
}

xray_export_all() {   # proto label
    local proto="$1" tag="${1}-ws" email name id out="" f n=0
    draw_header_mini; echo -e "\n${W}  Export all $2 accounts${N}\n"
    while read -r email; do
        [[ -z "$email" ]] && continue
        name="${email%@*}"; id="$(xray_get_secret "$tag" "$email")"
        out+="$(xray_account_text "$proto" "$id" "$name")"$'\n'"----------------------------------------"$'\n'
        n=$((n+1))
    done < <(jq -r --arg t "$tag" '.inbounds[] | select(.tag==$t) | .settings.clients[].email' "$XRAY_CONF")
    [[ $n -eq 0 ]] && { warn "No accounts."; pause; return; }
    f="$EXPORT_DIR/${proto}-all-$(date +%F-%H%M).txt"
    save_export "$f" "$out"
    ok "$n accounts exported: $f  (root-only; contains secrets)"
    pause
}

xray_menu() {   # proto label
    local proto="$1" label="$2" c
    while true; do
        draw_header_mini
        echo -e "\n${W}  $label Manager${N}\n"
        echo -e "  ${G} 1)${N} Create user          ${G} 2)${N} Delete user"
        echo -e "  ${G} 3)${N} List users           ${G} 4)${N} Active / Expired"
        echo -e "  ${G} 5)${N} Edit (renew/secret)  ${G} 6)${N} Suspend / Resume"
        echo -e "  ${G} 7)${N} Show link            ${G} 8)${N} Export account"
        echo -e "  ${G} 9)${N} Export all           ${G}10)${N} Connection settings"
        echo -e "  ${G}11)${N} Traffic usage        ${G}12)${N} Active connections"
        echo -e "  ${R} 0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) xray_create "$proto" "$label" ;;
            2) xray_delete "$proto" "$label" ;;
            3) draw_header_mini; echo -e "\n${W}  $label users${N}\n"; xray_status_list "$proto" "$label" all; pause ;;
            4) draw_header_mini; echo -e "\n${W}  $label - active${N}\n"; xray_status_list "$proto" "$label" active
               echo -e "${W}  $label - expired${N}\n"; xray_status_list "$proto" "$label" expired; pause ;;
            5) xray_edit_user "$proto" "$label" ;;
            6) xray_suspend "$proto" "$label" ;;
            7) xray_show "$proto" "$label" ;;
            8) xray_export_account "$proto" "$label" ;;
            9) xray_export_all "$proto" "$label" ;;
            10) xray_conn_info "$proto" "$label" ;;
            11) xray_traffic "$proto" "$label" ;;
            12) xray_connections "$proto" "$label" ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  V2 MODULE B : DOMAIN & SSL  /  SYSTEM MONITOR  /  SECURITY
# ============================================================================

# ---------------------------- DOMAIN & SSL ----------------------------------
is_cf_ip() {   # 0 if the IP is (very likely) a Cloudflare proxy address
    case "$1" in
        104.1[6-9].*|104.2[0-9].*|104.3[01].*|172.6[4-9].*|172.7[01].*|162.15[89].*|141.101.*|108.162.*|\
        188.114.*|190.93.*|103.21.244.*|103.22.20[0-3].*|103.31.[4-7].*|173.245.*|198.41.*|131.0.7[2-5].*|197.234.24[0-3].*)
            return 0 ;;
    esac
    return 1
}

domains_all() {
    local p; p="$(get_domain)"
    [[ -n "$p" ]] && echo "$p"
    [[ -s "$APP_DIR/domains" ]] && cat "$APP_DIR/domains"
    return 0
}

reissue_all() {   # Nginx server_name + one certificate for main + extra domains
    local p names="" d
    local -a dargs=() mail_opt=(--register-unsafely-without-email)
    p="$(get_domain)"; [[ -z "$p" ]] && { err "Set the main domain first."; return 1; }
    for d in $(domains_all); do names+="$d "; dargs+=(-d "$d"); done
    write_nginx_conf "${names% }" >>"$LOG_FILE" 2>&1 || return 1
    certbot --nginx --cert-name "$p" "${dargs[@]}" --expand --non-interactive --agree-tos --no-redirect \
        "${mail_opt[@]}" >>"$LOG_FILE" 2>&1 || return 1
    systemctl reload nginx
}

dm_list() {
    draw_header_mini; echo -e "\n${W}  Domains${N}\n"
    echo -e "  ${Y}Main :${N} ${G}$(get_domain || true)${N}"
    if [[ -s "$APP_DIR/domains" ]]; then
        while read -r d; do echo -e "  ${Y}Extra:${N} ${G}$d${N}"; done < "$APP_DIR/domains"
    else
        echo -e "  ${Y}Extra:${N} (none)"
    fi
    pause
}

dm_add() {
    local d
    draw_header_mini; echo -e "\n${W}  Add extra domain${N}\n"
    [[ -z "$(get_domain)" ]] && { err "Set the main domain first (option 1)."; pause; return; }
    read -rp "  Extra domain : " d; d="${d,,}"; d="${d// /}"
    domains_all | grep -qx "$d" && { err "Domain already added."; pause; return; }
    check_domain_dns "$d" || { pause; return; }
    echo "$d" >> "$APP_DIR/domains"
    info "Requesting certificate for all domains..."
    if reissue_all; then ok "Domain added and SSL updated."
    else
        sed -i "/^${d//./\\.}\$/d" "$APP_DIR/domains"
        err "Failed. Last log lines:"; tail -6 "$LOG_FILE"
    fi
    pause
}

dm_remove() {
    local d
    draw_header_mini; echo -e "\n${W}  Remove extra domain${N}\n"
    [[ -s "$APP_DIR/domains" ]] || { warn "No extra domains."; pause; return; }
    cat "$APP_DIR/domains" | sed 's/^/  /'; echo
    read -rp "  Domain to remove : " d; d="${d,,}"
    grep -qx "$d" "$APP_DIR/domains" || { err "Not in the list."; pause; return; }
    confirm "Remove $d from Nginx?" || { pause; return; }
    sed -i "/^${d//./\\.}\$/d" "$APP_DIR/domains"
    write_nginx_conf "$(domains_all | tr '\n' ' ')" >>"$LOG_FILE" 2>&1
    ok "Removed. (The certificate keeps the old name until the next re-issue.)"
    pause
}

dm_dns() {
    local d t a ip
    draw_header_mini; echo -e "\n${W}  DNS records${N}\n"
    read -rp "  Domain [$(get_domain)] : " d; d="${d:-$(get_domain)}"; d="${d,,}"
    valid_domain "$d" || { err "Invalid domain."; pause; return; }
    ip="$(get_ip)"; echo -e "  ${Y}Server IP:${N} $ip"
    for t in A AAAA CNAME NS; do
        echo -e "  ${Y}${t}:${N} $(dig +short "$t" "$d" 2>/dev/null | tr '\n' ' ')"
    done
    a="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9.]+$' | head -1)"
    if [[ -z "$a" ]]; then warn "No A record found."
    elif [[ "$a" == "$ip" ]]; then ok "A record points to this server (DNS only)."
    elif is_cf_ip "$a"; then warn "Resolves to Cloudflare (orange cloud = proxied)."
    else warn "A record points to another IP."; fi
    pause
}

dm_verify() {
    local d
    draw_header_mini; echo -e "\n${W}  Verify domain -> server${N}\n"
    read -rp "  Domain [$(get_domain)] : " d; d="${d:-$(get_domain)}"; d="${d,,}"
    check_domain_dns "$d"
    pause
}

dm_install() {
    draw_header_mini; echo -e "\n${W}  Install / re-issue SSL${N}\n"
    [[ -z "$(get_domain)" ]] && { err "Set the main domain first (option 1)."; pause; return; }
    check_domain_dns "$(get_domain)" || { pause; return; }
    info "Requesting certificate (may take a minute)..."
    if reissue_all; then ok "SSL installed."; else err "Failed. Last log lines:"; tail -6 "$LOG_FILE"; fi
    pause
}

dm_renew() {
    draw_header_mini; echo -e "\n${W}  Renew SSL now${N}\n"
    if certbot renew --no-random-sleep-on-renew 2>&1 | tail -12; then systemctl reload nginx 2>/dev/null; fi
    pause
}

dm_auto() {
    draw_header_mini; echo -e "\n${W}  Auto-renew${N}\n"
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/eyad-reload.sh
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/eyad-reload.sh
    systemctl enable --now certbot.timer >/dev/null 2>&1
    echo -e "  ${Y}certbot.timer:${N} $(systemctl is-active certbot.timer 2>/dev/null) / $(systemctl is-enabled certbot.timer 2>/dev/null)"
    systemctl list-timers certbot.timer --no-pager 2>/dev/null | head -3
    confirm "Run a renewal dry-run test?" && certbot renew --dry-run 2>&1 | tail -8
    pause
}

dm_expiry() {
    local c d end left
    draw_header_mini; echo -e "\n${W}  Certificates${N}\n"
    for c in /etc/letsencrypt/live/*/cert.pem; do
        [[ -f "$c" ]] || continue
        d="$(basename "$(dirname "$c")")"
        end="$(openssl x509 -enddate -noout -in "$c" | cut -d= -f2)"
        left=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
        if (( left < 15 )); then echo -e "  ${R}$d${N}  expires $(date -d "$end" +%F)  (${left} days left!)"
        else echo -e "  ${G}$d${N}  expires $(date -d "$end" +%F)  (${left} days left)"; fi
        echo -e "    ${Y}names:${N} $(openssl x509 -noout -ext subjectAltName -in "$c" 2>/dev/null | tail -1 | sed 's/DNS://g; s/^ *//')"
    done
    has_tls || warn "No certificate found for the main domain."
    pause
}

dm_https() {
    local d r
    draw_header_mini; echo -e "\n${W}  Check HTTPS${N}\n"
    read -rp "  Domain [$(get_domain)] : " d; d="${d:-$(get_domain)}"
    valid_domain "${d,,}" || { err "Invalid domain."; pause; return; }
    r="$(curl -s -o /dev/null --max-time 10 -w '%{http_code} %{ssl_verify_result} %{time_total}s' "https://${d}/" 2>/dev/null)"
    if [[ -z "$r" || "$r" == 000* ]]; then err "HTTPS connection failed."; else
        echo -e "  ${Y}HTTP code / TLS verify / time:${N} $r"
        [[ "$r" == *" 0 "* ]] && ok "HTTPS OK, certificate is valid." || warn "Certificate not verified (code != 0)."
    fi
    pause
}

domain_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  DOMAIN & SSL${N}\n"
        echo -e "  ${G} 1)${N} Set main domain + SSL    ${G} 2)${N} Add extra domain"
        echo -e "  ${G} 3)${N} Remove extra domain      ${G} 4)${N} List domains"
        echo -e "  ${G} 5)${N} Check DNS records        ${G} 6)${N} Verify domain -> server"
        echo -e "  ${G} 7)${N} Install / re-issue SSL   ${G} 8)${N} Renew SSL now"
        echo -e "  ${G} 9)${N} Auto-renew               ${G}10)${N} Certificate expiry"
        echo -e "  ${G}11)${N} Check HTTPS"
        echo -e "  ${R} 0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) domain_setup ;; 2) dm_add ;; 3) dm_remove ;; 4) dm_list ;;
            5) dm_dns ;; 6) dm_verify ;; 7) dm_install ;; 8) dm_renew ;;
            9) dm_auto ;; 10) dm_expiry ;; 11) dm_https ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ---------------------------- SYSTEM MONITOR --------------------------------
cpu_usage() {
    local u1 n1 s1 i1 w1 x1 y1 z1 u2 n2 s2 i2 w2 x2 y2 z2 t1 t2
    read -r _ u1 n1 s1 i1 w1 x1 y1 z1 _ < /proc/stat; sleep 1
    read -r _ u2 n2 s2 i2 w2 x2 y2 z2 _ < /proc/stat
    t1=$((u1+n1+s1+i1+w1+x1+y1+z1)); t2=$((u2+n2+s2+i2+w2+x2+y2+z2))
    awk -v dt=$((t2-t1)) -v di=$(( (i2+w2) - (i1+w1) )) 'BEGIN{ if (dt<=0) print "0.0"; else printf "%.1f", (dt-di)*100/dt }'
}

main_iface() { ip route show default 2>/dev/null | awk '{print $5; exit}'; }

net_bytes() {   # iface -> "rx tx"
    awk -v i="$1:" '$1==i {print $2, $10}' /proc/net/dev
}

net_rate() {    # iface -> prints "down/s up/s" (1s sample)
    local a b rx1 tx1 rx2 tx2
    read -r rx1 tx1 <<<"$(net_bytes "$1")"; sleep 1; read -r rx2 tx2 <<<"$(net_bytes "$1")"
    awk -v d=$((rx2-rx1)) -v u=$((tx2-tx1)) 'BEGIN{printf "down %.1f KB/s  up %.1f KB/s", d/1024, u/1024}'
}

mon_overview() {
    local cpu
    draw_header_mini; echo -e "\n${W}  System overview${N}\n"
    cpu="$(cpu_usage)"
    echo -e "  ${Y}CPU usage  :${N} ${cpu}%   ($(nproc) cores)"
    echo -e "  ${Y}Load avg   :${N} $(cut -d' ' -f1-3 /proc/loadavg)"
    echo -e "  ${Y}RAM        :${N} $(free -m | awk '/^Mem:/{printf "%s / %s MB (%.0f%%)", $3, $2, $3*100/$2}')"
    echo -e "  ${Y}Swap       :${N} $(free -m | awk '/^Swap:/{ if ($2>0) printf "%s / %s MB", $3, $2; else print "none"}')"
    echo -e "  ${Y}Disk /     :${N} $(df -h / | awk 'NR==2{printf "%s used of %s (%s)", $3, $2, $5}')"
    echo -e "  ${Y}Uptime     :${N} $(uptime -p | sed 's/^up //')"
    echo -e "  ${Y}Public IP  :${N} $(get_ip)"
    echo -e "  ${Y}Ubuntu     :${N} $(lsb_release -ds 2>/dev/null | tr -d '"')   kernel $(uname -r)"
    pause
}

mon_network() {
    local i; i="$(main_iface)"
    draw_header_mini; echo -e "\n${W}  Network traffic${N}\n"
    [[ -z "$i" ]] && { err "No default interface."; pause; return; }
    read -r rx tx <<<"$(net_bytes "$i")"
    echo -e "  ${Y}Interface   :${N} $i"
    echo -e "  ${Y}Total since boot:${N} down $(mb "$rx")   up $(mb "$tx")"
    echo -e "  ${Y}Now (1s)    :${N} $(net_rate "$i")"
    pause
}

mon_services() {
    local s st
    draw_header_mini; echo -e "\n${W}  Running services${N}\n"
    for s in xray nginx ssh eyad-ws-ssh eyad-limiter fail2ban ufw cron certbot.timer; do
        st="$(systemctl is-active "$s" 2>/dev/null)"
        if [[ "$st" == "active" ]]; then printf "  ${G}%-16s %s${N}\n" "$s" "active"
        else printf "  ${Y}%-16s %s${N}\n" "$s" "${st:-not installed}"; fi
    done
    pause
}

mon_connections() {
    local p
    draw_header_mini; echo -e "\n${W}  Active connections${N}\n"
    echo -e "  ${Y}Total established:${N} $(ss -Htn state established 2>/dev/null | wc -l)"
    for p in 22 80 443 8080; do
        echo -e "  ${Y}Port $p:${N} $(ss -Htn state established "( sport = :$p )" 2>/dev/null | wc -l)"
    done
    echo -e "\n  ${W}Top client IPs (ports 80/443):${N}"
    ss -Htn state established '( sport = :80 or sport = :443 )' 2>/dev/null | awk '{print $4}' \
        | sed -E 's/:[0-9]+$//; s/^\[::ffff:(.*)\]$/\1/; s/[][]//g' | sort | uniq -c | sort -rn | head -8 \
        | awk '{printf "    %-5s %s\n", $1, $2}'
    pause
}

mon_speed() {
    local d u
    draw_header_mini; echo -e "\n${W}  Network speed test${N}\n"
    echo -e "  ${Y}Latency (1.1.1.1):${N} $(ping -c3 -q 1.1.1.1 2>/dev/null | awk -F'/' '/rtt|round-trip/{print $5" ms"}')"
    info "Download test (10s max)..."
    d="$(curl -s -o /dev/null --max-time 10 -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=100000000' 2>/dev/null)"
    echo -e "  ${Y}Download:${N} $(awk -v s="${d:-0}" 'BEGIN{printf "%.1f Mbit/s", s*8/1000000}')"
    info "Upload test (15s max)..."
    u="$(head -c 25000000 /dev/zero | curl -s -o /dev/null --max-time 15 -X POST --data-binary @- -w '%{speed_upload}' 'https://speed.cloudflare.com/__up' 2>/dev/null)"
    echo -e "  ${Y}Upload  :${N} $(awk -v s="${u:-0}" 'BEGIN{printf "%.1f Mbit/s", s*8/1000000}')"
    pause
}

mon_live() {
    local k i cpu
    i="$(main_iface)"
    while true; do
        clear
        cpu="$(cpu_usage)"
        echo -e "${Y}  EYAD TECH - live monitor  (press any key to exit)${N}\n"
        echo -e "  ${Y}CPU     :${N} ${cpu}%    ${Y}Load:${N} $(cut -d' ' -f1-3 /proc/loadavg)"
        echo -e "  ${Y}RAM     :${N} $(free -m | awk '/^Mem:/{printf "%s / %s MB (%.0f%%)", $3, $2, $3*100/$2}')"
        echo -e "  ${Y}Disk /  :${N} $(df -h / | awk 'NR==2{print $5" used"}')"
        echo -e "  ${Y}Network :${N} $(net_rate "$i")"
        echo -e "  ${Y}Conns   :${N} $(ss -Htn state established 2>/dev/null | wc -l) established"
        echo -e "\n  ${W}Top processes${N}"
        ps -eo comm,%cpu,%mem --sort=-%cpu 2>/dev/null | head -6 | awk '{printf "    %-18s %5s%% CPU %5s%% MEM\n", $1, $2, $3}'
        read -rsn1 -t 2 k && break
    done
}

monitor_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  SYSTEM MONITOR${N}\n"
        echo -e "  ${G}1)${N} Overview (CPU/RAM/Disk/Load/IP/Ubuntu)"
        echo -e "  ${G}2)${N} Network traffic       ${G}3)${N} Running services"
        echo -e "  ${G}4)${N} Active connections    ${G}5)${N} Speed test"
        echo -e "  ${G}6)${N} Live monitor"
        echo -e "  ${R}0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) mon_overview ;; 2) mon_network ;; 3) mon_services ;;
            4) mon_connections ;; 5) mon_speed ;; 6) mon_live ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ------------------------------- SECURITY -----------------------------------
auth_lines() {   # recent sshd auth lines (journal or auth.log)
    if [[ -f /var/log/auth.log ]]; then tail -n 30000 /var/log/auth.log
    else journalctl -u ssh -u sshd --no-pager -o cat -n 30000 2>/dev/null; fi
}

fail_ips() {     # prints "count ip"
    auth_lines | grep -E 'Failed password|Invalid user|authentication failure|Connection closed by invalid user' \
        | grep -oE 'from ([0-9]{1,3}\.){3}[0-9]{1,3}' | awk '{print $2}' | sort | uniq -c | sort -rn
}

sec_status() {
    local pa pr
    draw_header_mini; echo -e "\n${W}  Protection status${N}\n"
    pa="$(sshd -T 2>/dev/null | awk '/^passwordauthentication /{print $2}')"
    pr="$(sshd -T 2>/dev/null | awk '/^permitrootlogin /{print $2}')"
    echo -e "  ${Y}UFW firewall      :${N} $(ufw status 2>/dev/null | head -1 | sed 's/Status: //')"
    echo -e "  ${Y}Fail2Ban          :${N} $(systemctl is-active fail2ban 2>/dev/null)"
    echo -e "  ${Y}SSH password auth :${N} ${pa:-?}   ${Y}Root login:${N} ${pr:-?}"
    echo -e "  ${Y}Auto security upd.:${N} $(systemctl is-enabled unattended-upgrades 2>/dev/null || echo not-installed)"
    echo -e "  ${Y}Failed logins     :${N} $(fail_ips | awk '{s+=$1} END{print s+0}') recent attempts from $(fail_ips | wc -l) IPs"
    echo -e "  ${Y}Listening ports   :${N} $(ss -Htln | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')"
    echo -e "\n  ${C}Note:${N} SSH users connecting through port 80/443 appear as 127.0.0.1 in SSH logs."
    pause
}

sec_failed() {
    draw_header_mini; echo -e "\n${W}  Failed login attempts (top IPs)${N}\n"
    printf "  ${W}%-8s %s${N}\n" "Count" "IP"
    fail_ips | head -15 | awk '{printf "  %-8s %s\n", $1, $2}'
    [[ -z "$(fail_ips | head -1)" ]] && echo -e "  ${G}No failed attempts found.${N}"
    pause
}

sec_history() {
    draw_header_mini; echo -e "\n${W}  SSH login history${N}\n"
    last -n 20 -a 2>/dev/null | head -22
    echo; echo -e "  ${W}Failed (btmp):${N}"; lastb -n 10 2>/dev/null | head -12
    pause
}

sec_suspicious() {
    local th ip
    draw_header_mini; echo -e "\n${W}  Suspicious login attempts${N}\n"
    ask_num "Flag IPs with at least N failures" 10 1 1000 || { pause; return; }; th="$NUM"
    fail_ips | awk -v t="$th" '$1>=t {printf "  %-8s %s\n", $1, $2}'
    echo; echo -e "  ${Y}Invalid users tried:${N}"
    auth_lines | grep -oE 'Invalid user [^ ]+' | awk '{print $3}' | sort | uniq -c | sort -rn | head -8 | awk '{printf "    %-6s %s\n", $1, $2}'
    echo
    read -rp "  IP to block with UFW (empty = skip) : " ip
    if [[ -n "$ip" ]]; then
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && confirm "Block $ip?"; then ufw deny from "$ip" >>"$LOG_FILE" 2>&1 && ok "Blocked $ip."; else warn "Skipped."; fi
    fi
    pause
}

f2b_install() {   # [maxretry] [bantime]
    local ign="127.0.0.1/8 ::1" sp
    ensure_pkg fail2ban fail2ban-client || { err "Could not install fail2ban."; return 1; }
    [[ -n "$SSH_CLIENT" ]] && ign+=" ${SSH_CLIENT%% *}"
    sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
    cat > /etc/fail2ban/jail.d/eyadtech.local <<EOF
[DEFAULT]
ignoreip = $ign

[sshd]
enabled = true
port = $sp
backend = systemd
maxretry = ${1:-5}
findtime = 10m
bantime = ${2:-1h}
EOF
    systemctl enable fail2ban >/dev/null 2>&1; systemctl restart fail2ban
}

sec_f2b() {
    local c ip mr bt
    while true; do
        draw_header_mini; echo -e "\n${W}  Fail2Ban${N}\n"
        echo -e "  ${Y}Status:${N} $(systemctl is-active fail2ban 2>/dev/null || echo 'not installed')\n"
        echo -e "  ${G}1)${N} Install / enable (SSH jail)   ${G}2)${N} Show status + banned IPs"
        echo -e "  ${G}3)${N} Unban IP                      ${G}4)${N} Ban IP"
        echo -e "  ${G}5)${N} Change maxretry / bantime     ${G}6)${N} Disable"
        echo -e "  ${R}0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) f2b_install && ok "Fail2Ban active (maxretry 5, ban 1h, your IP whitelisted)." || true; pause ;;
            2) fail2ban-client status sshd 2>&1 | sed 's/^/  /'; pause ;;
            3) read -rp "  IP to unban : " ip; fail2ban-client set sshd unbanip "$ip" 2>&1 | sed 's/^/  /'; pause ;;
            4) read -rp "  IP to ban : " ip
               [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && fail2ban-client set sshd banip "$ip" 2>&1 | sed 's/^/  /' || err "Invalid IP"; pause ;;
            5) ask_num "maxretry" 5 1 50 || { pause; continue; }; mr="$NUM"
               read -rp "  bantime (e.g. 30m, 1h, 1d) [1h] : " bt; bt="${bt:-1h}"
               [[ "$bt" =~ ^[0-9]+[smhd]$ ]] || { err "Invalid bantime"; pause; continue; }
               f2b_install "$mr" "$bt" && ok "Updated."; pause ;;
            6) confirm "Stop and disable Fail2Ban?" && { systemctl disable --now fail2ban >/dev/null 2>&1; ok "Disabled."; }; pause ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

sec_updates() {
    local n
    draw_header_mini; echo -e "\n${W}  Security updates${N}\n"
    info "Checking (apt update)..."
    apt-get update -y >>"$LOG_FILE" 2>&1
    n="$(apt-get -s dist-upgrade 2>/dev/null | grep '^Inst' | grep -ci security)"
    echo -e "  ${Y}Pending security updates:${N} ${n:-0}"
    apt-get -s dist-upgrade 2>/dev/null | grep '^Inst' | grep -i security | awk '{print "    "$2}' | head -15
    echo
    if [[ "${n:-0}" -gt 0 ]] && confirm "Install security updates now?"; then
        ensure_pkg unattended-upgrades unattended-upgrade && unattended-upgrade -v 2>&1 | tail -5
        ok "Done. Reboot may be required (check /var/run/reboot-required)."
    fi
    if confirm "Enable automatic daily security updates?"; then
        ensure_pkg unattended-upgrades unattended-upgrade
        printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
        ok "Enabled."
    fi
    [[ -f /var/run/reboot-required ]] && warn "Reboot required."
    pause
}

sec_ports() {
    draw_header_mini; echo -e "\n${W}  Open (listening) ports${N}\n"
    ss -tulpn 2>/dev/null | awk 'NR==1{printf "  %-5s %-24s %s\n", "Proto","Local address","Process"} NR>1{printf "  %-5s %-24s %s\n", $1, $5, $7}' | head -30
    pause
}

sec_users() {
    local c u
    while true; do
        draw_header_mini; echo -e "\n${W}  Users & permissions${N}\n"
        printf "  ${W}%-14s %-6s %-9s %s${N}\n" "User" "UID" "State" "Groups"
        awk -F: '$3==0 || ($3>=1000 && $1!="nobody"){print $1, $3}' /etc/passwd | while read -r u id; do
            printf "  ${G}%-14s %-6s %-9s %s${N}\n" "$u" "$id" "$(passwd -S "$u" 2>/dev/null | awk '{print ($2=="L")?"locked":"open"}')" "$(id -nG "$u" | tr ' ' ',')"
        done
        echo; echo -e "  ${G}1)${N} Lock user  ${G}2)${N} Unlock user  ${G}3)${N} Add to sudo  ${G}4)${N} Remove from sudo  ${R}0)${N} Back"
        read -rp "  Select: " c
        case "$c" in
            1|2|3|4)
                read -rp "  Username : " u
                if [[ "$u" == "root" ]] || ! valid_name "$u" || ! id "$u" &>/dev/null; then err "Invalid or protected user."; pause; continue; fi
                case "$c" in
                    1) confirm "Lock $u?" && usermod -L "$u" && pkill -KILL -u "$u" 2>/dev/null && ok "Locked." ;;
                    2) usermod -U "$u" && ok "Unlocked." ;;
                    3) confirm "Give $u full sudo (admin) rights?" && usermod -aG sudo "$u" && ok "Added to sudo." ;;
                    4) if [[ "$(getent group sudo | cut -d: -f4 | tr ',' '\n' | grep -vc "^$u\$")" -lt 1 ]]; then err "Refused: $u is the only sudo user."
                       else confirm "Remove $u from sudo?" && gpasswd -d "$u" sudo >/dev/null && ok "Removed."; fi ;;
                esac; pause ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

security_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  SECURITY${N}\n"
        echo -e "  ${G}1)${N} Protection status          ${G}2)${N} Failed login attempts"
        echo -e "  ${G}3)${N} SSH login history          ${G}4)${N} Suspicious attempts"
        echo -e "  ${G}5)${N} Fail2Ban                   ${G}6)${N} Security updates"
        echo -e "  ${G}7)${N} Open ports                 ${G}8)${N} Users & permissions"
        echo -e "  ${R}0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) sec_status ;; 2) sec_failed ;; 3) sec_history ;; 4) sec_suspicious ;;
            5) sec_f2b ;; 6) sec_updates ;; 7) sec_ports ;; 8) sec_users ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  V2 MODULE C : BACKUP & RESTORE  /  FIREWALL  /  LOGS  /  SERVER TOOLS
# ============================================================================

# ---------------------------- BACKUP & RESTORE ------------------------------
backup_keep() {
    local k; k="$(awk -F= '/^KEEP=/{print $2}' "$APP_DIR/backup.conf" 2>/dev/null)"
    [[ "$k" =~ ^[0-9]+$ ]] && echo "$k" || echo 7
}

backup_prune() {
    local keep; keep="$(backup_keep)"
    ls -1t "$BACKUP_DIR"/eyad-* 2>/dev/null | tail -n +$((keep+1)) | xargs -r rm -f
}

backup_staging() {   # <dir> <full|db>
    local st="$1" mode="$2" u
    mkdir -p "$st"/{eyadtech,xray,nginx,ssh,misc}
    cp -a "$APP_DIR/." "$st/eyadtech/" 2>/dev/null
    rm -f "$st/eyadtech/server_info"
    [[ -f "$XRAY_CONF" ]] && cp -a "$XRAY_CONF" "$st/xray/config.json"
    [[ "$mode" == "full" ]] || return 0
    [[ -f "$NGINX_CONF"  ]] && cp -a "$NGINX_CONF"  "$st/nginx/eyadtech.conf"
    [[ -f "$DOMAIN_FILE" ]] && cp -a "$DOMAIN_FILE" "$st/misc/eyadtech_domain"
    [[ -f "$BANNER_CONF" ]] && cp -a "$BANNER_CONF" "$st/ssh/"
    [[ -d /etc/letsencrypt ]] && cp -a /etc/letsencrypt "$st/letsencrypt"
    : > "$st/ssh/accounts.passwd"; : > "$st/ssh/accounts.shadow"
    while read -r u; do
        ssh_is_managed "$u" || continue
        getent passwd "$u" >> "$st/ssh/accounts.passwd"
        getent shadow "$u" >> "$st/ssh/accounts.shadow"
    done < <(ssh_users)
    chmod 600 "$st/ssh/accounts.shadow"
}

create_backup() {    # create_backup [full|db] [passphrase]  -> BACKUP_LAST
    local mode="${1:-full}" pw="$2" st name out
    mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
    st="$(mktemp -d)" || return 1
    backup_staging "$st" "$mode"
    if [[ "$mode" == "db" ]]; then name="eyad-db-$(date +%Y%m%d-%H%M%S)"; else name="eyad-backup-$(date +%Y%m%d-%H%M%S)"; fi
    out="$BACKUP_DIR/$name.tar.gz"
    ( umask 077; tar -czf "$out" -C "$st" . ) || { rm -rf "$st"; return 1; }
    rm -rf "$st"
    if [[ -n "$pw" ]]; then
        printf '%s' "$pw" | openssl enc -aes-256-cbc -pbkdf2 -salt -in "$out" -out "$out.enc" -pass stdin \
            && rm -f "$out" && out="$out.enc"
    fi
    chmod 600 "$out"; BACKUP_LAST="$out"
    backup_prune
}

backup_list() {   # fills BK array and prints it
    mapfile -t BK < <(ls -1t "$BACKUP_DIR"/eyad-* 2>/dev/null)
    local i f
    if [[ ${#BK[@]} -eq 0 ]]; then echo -e "  ${Y}(no backups yet)${N}"; return 1; fi
    for i in "${!BK[@]}"; do
        f="${BK[$i]}"
        printf "  ${G}%2s) %-42s %8s  %s${N}\n" "$((i+1))" "$(basename "$f")" "$(du -h "$f" | cut -f1)" "$(date -r "$f" '+%F %H:%M')"
    done
}

backup_pick() {   # -> PICKED file
    backup_list || return 1
    echo; read -rp "  Backup number : " n
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#BK[@]} )) || { err "Invalid number."; return 1; }
    PICKED="${BK[$((n-1))]}"
}

backup_create_ui() {
    local mode="$1" pw="" pw2
    draw_header_mini; echo -e "\n${W}  Create backup ($mode)${N}\n"
    echo -e "  ${Y}Contains secrets (UUIDs, password hashes, SSL keys).${N}"
    if confirm "Encrypt with a passphrase (recommended)?"; then
        read -rsp "  Passphrase : " pw; echo; read -rsp "  Repeat     : " pw2; echo
        [[ "$pw" == "$pw2" && -n "$pw" ]] || { err "Passphrases differ / empty."; pause; return; }
    fi
    if create_backup "$mode" "$pw"; then ok "Backup created: $BACKUP_LAST"; else err "Backup failed."; fi
    pause
}

backup_restore() {
    local f plain st u line h exp ex scope n
    draw_header_mini; echo -e "\n${W}  Restore backup${N}\n"
    backup_pick || { pause; return; }
    f="$PICKED"; plain="$f"
    st="$(mktemp -d)"
    if [[ "$f" == *.enc ]]; then
        read -rsp "  Passphrase : " pw; echo
        plain="$st/dec.tar.gz"
        printf '%s' "$pw" | openssl enc -d -aes-256-cbc -pbkdf2 -in "$f" -out "$plain" -pass stdin 2>/dev/null \
            || { err "Wrong passphrase / corrupt file."; rm -rf "$st"; pause; return; }
    fi
    mkdir -p "$st/x"
    tar -xzf "$plain" -C "$st/x" 2>/dev/null || { err "Cannot read archive."; rm -rf "$st"; pause; return; }
    echo -e "  ${Y}Archive contains:${N} $(ls "$st/x" | tr '\n' ' ')"
    echo -e "  ${G}1)${N} Everything   ${G}2)${N} Xray + database only   ${G}3)${N} SSH accounts only"
    read -rp "  Restore what? " scope
    [[ "$scope" =~ ^[123]$ ]] || { warn "Cancelled."; rm -rf "$st"; pause; return; }
    warn "This overwrites current settings. A safety backup of the current state is made first."
    confirm "Continue with restore?" || { warn "Cancelled."; rm -rf "$st"; pause; return; }
    create_backup full >/dev/null 2>&1 && info "Safety backup: $BACKUP_LAST"

    if [[ "$scope" == 1 || "$scope" == 2 ]]; then
        [[ -d "$st/x/eyadtech" ]] && cp -a "$st/x/eyadtech/." "$APP_DIR/" && ok "Database files restored."
        if [[ -f "$st/x/xray/config.json" ]]; then
            cp -a "$XRAY_CONF" "$XRAY_CONF.pre-restore" 2>/dev/null
            cp "$st/x/xray/config.json" "$XRAY_CONF"; chmod 644 "$XRAY_CONF"
            if xray run -test -c "$XRAY_CONF" >/dev/null 2>&1 && systemctl restart xray && sleep 1 && systemctl is-active --quiet xray; then ok "Xray config restored."
            else err "Restored Xray config invalid - rolled back."; cp -a "$XRAY_CONF.pre-restore" "$XRAY_CONF"; systemctl restart xray; fi
        fi
    fi
    if [[ "$scope" == 1 ]]; then
        [[ -d "$st/x/letsencrypt" ]] && { mkdir -p /etc/letsencrypt; cp -a "$st/x/letsencrypt/." /etc/letsencrypt/; ok "SSL certificates restored."; }
        [[ -f "$st/x/misc/eyadtech_domain" ]] && cp -a "$st/x/misc/eyadtech_domain" "$DOMAIN_FILE"
        if [[ -f "$st/x/nginx/eyadtech.conf" ]]; then
            cp -a "$NGINX_CONF" "$NGINX_CONF.pre-restore" 2>/dev/null
            cp "$st/x/nginx/eyadtech.conf" "$NGINX_CONF"
            if nginx -t >/dev/null 2>&1; then systemctl reload nginx; ok "Nginx config restored."
            else err "Restored Nginx config invalid - rolled back."; cp -a "$NGINX_CONF.pre-restore" "$NGINX_CONF"; fi
        fi
        if [[ -f "$st/x/ssh/$(basename "$BANNER_CONF")" ]]; then
            cp -a "$st/x/ssh/$(basename "$BANNER_CONF")" "$BANNER_CONF"
            sshd -t 2>/dev/null && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; } || rm -f "$BANNER_CONF"
        fi
    fi
    if [[ "$scope" == 1 || "$scope" == 3 ]] && [[ -s "$st/x/ssh/accounts.passwd" ]]; then
        n=0
        while IFS=: read -r u _; do
            [[ -n "$u" ]] || continue
            id "$u" &>/dev/null && continue
            line="$(grep "^${u}:" "$st/x/ssh/accounts.shadow")"
            h="$(cut -d: -f2 <<<"$line")"; ex="$(cut -d: -f8 <<<"$line")"
            if [[ -n "$ex" && "$ex" != "-1" ]]; then exp="$(date -u -d "@$((ex*86400))" +%F)"; useradd -M -s /bin/false -p "$h" -e "$exp" "$u" 2>/dev/null && n=$((n+1))
            else useradd -M -s /bin/false -p "$h" "$u" 2>/dev/null && n=$((n+1)); fi
        done < "$st/x/ssh/accounts.passwd"
        ok "$n SSH accounts restored (existing ones were kept)."
    fi
    rm -rf "$st"
    ok "Restore finished."
    pause
}

serve_once() {   # serve_once <file> <port> <token> <seconds>
    python3 - "$@" <<'PYEOF'
import sys, os, threading, http.server
f, port, token, tmo = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/" + token:
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(os.path.getsize(f)))
        self.send_header("Content-Disposition", 'attachment; filename="%s"' % os.path.basename(f))
        self.end_headers()
        with open(f, "rb") as fh:
            self.wfile.write(fh.read())
        threading.Thread(target=self.server.shutdown, daemon=True).start()
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("0.0.0.0", port), H)
t = threading.Timer(tmo, srv.shutdown); t.daemon = True; t.start()
srv.serve_forever()
PYEOF
}

backup_download() {
    local port tok
    draw_header_mini; echo -e "\n${W}  Download a backup${N}\n"
    backup_pick || { pause; return; }
    echo; echo -e "  ${Y}Safest (from your PC/Termux):${N}"
    echo -e "  ${G}scp root@$(get_ip):$PICKED .${N}\n"
    if confirm "Create a one-time download link (5 min, plain HTTP)?"; then
        [[ "$PICKED" == *.enc ]] || warn "This backup is NOT encrypted and HTTP is not encrypted either!"
        confirm "Open a temporary port for the download?" || { pause; return; }
        port=$((RANDOM % 40000 + 20000)); tok="$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        ufw allow "${port}/tcp" >/dev/null 2>&1
        echo -e "\n  ${G}http://$(get_ip):${port}/${tok}${N}"
        echo -e "  ${Y}Open it now. The link dies after one download or 5 minutes.${N}"
        serve_once "$PICKED" "$port" "$tok" 300
        ufw --force delete allow "${port}/tcp" >/dev/null 2>&1
        ok "Link closed."
    fi
    pause
}

backup_schedule() {
    local c k
    draw_header_mini; echo -e "\n${W}  Schedule backups${N}\n"
    echo -e "  ${Y}Current:${N} $(cat /etc/cron.d/eyadtech-backup 2>/dev/null | awk '!/^#/ && NF{print $1,$2,$3,$4,$5}' || true)   ${Y}Keep:${N} $(backup_keep)"
    echo -e "  ${G}1)${N} Daily 03:00  ${G}2)${N} Weekly (Sunday 03:00)  ${G}3)${N} Off  ${G}4)${N} Set copies to keep"
    read -rp "  Select: " c
    case "$c" in
        1) echo '0 3 * * * root /usr/local/bin/menu --backup >/dev/null 2>&1' > /etc/cron.d/eyadtech-backup; ok "Daily backup enabled (unencrypted, root-only folder)." ;;
        2) echo '0 3 * * 0 root /usr/local/bin/menu --backup >/dev/null 2>&1' > /etc/cron.d/eyadtech-backup; ok "Weekly backup enabled." ;;
        3) rm -f /etc/cron.d/eyadtech-backup; ok "Scheduled backups off." ;;
        4) ask_num "Copies to keep" 7 1 100 || { pause; return; }; k="$NUM"
           mkdir -p "$APP_DIR"; echo "KEEP=$k" > "$APP_DIR/backup.conf"; backup_prune; ok "Keeping the newest $k backups." ;;
        *) warn "Invalid option" ;;
    esac
    pause
}

backup_manage() {
    local c
    draw_header_mini; echo -e "\n${W}  Manage old backups${N}\n"
    backup_list || { pause; return; }
    echo; echo -e "  ${G}1)${N} Delete one   ${G}2)${N} Delete all older than the newest $(backup_keep)   ${R}0)${N} Back"
    read -rp "  Select: " c
    case "$c" in
        1) backup_pick && confirm "Delete $(basename "$PICKED")?" && rm -f "$PICKED" && ok "Deleted." ;;
        2) confirm "Prune to the newest $(backup_keep)?" && backup_prune && ok "Done." ;;
    esac
    pause
}

backup_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  BACKUP & RESTORE${N}\n"
        echo -e "  ${G}1)${N} Backup everything (config+accounts+SSL)"
        echo -e "  ${G}2)${N} Backup database only (users/limits/messages)"
        echo -e "  ${G}3)${N} Restore            ${G}4)${N} List backups"
        echo -e "  ${G}5)${N} Download           ${G}6)${N} Schedule / retention"
        echo -e "  ${G}7)${N} Manage old backups"
        echo -e "  ${R}0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) backup_create_ui full ;; 2) backup_create_ui db ;; 3) backup_restore ;;
            4) draw_header_mini; echo -e "\n${W}  Backups in $BACKUP_DIR${N}\n"; backup_list; pause ;;
            5) backup_download ;; 6) backup_schedule ;; 7) backup_manage ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ------------------------------- FIREWALL -----------------------------------
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_ip()   { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]]; }
protected_port() { [[ "$1" == 22 || "$1" == 80 || "$1" == 443 || "$1" == "$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)" ]]; }

fw_open() {
    local p pr
    draw_header_mini; echo -e "\n${W}  Open a port${N}\n"
    read -rp "  Port (1-65535) : " p; valid_port "$p" || { err "Invalid port."; pause; return; }
    read -rp "  Protocol tcp/udp/both [tcp] : " pr; pr="${pr:-tcp}"
    case "$pr" in tcp|udp) ufw allow "$p/$pr" ;; both) ufw allow "$p" ;; *) err "Invalid protocol."; pause; return ;; esac | sed 's/^/  /'
    pause
}

fw_close() {
    local p pr conf
    draw_header_mini; echo -e "\n${W}  Close a port${N}\n"
    read -rp "  Port : " p; valid_port "$p" || { err "Invalid port."; pause; return; }
    if protected_port "$p"; then
        warn "Port $p is used by SSH / web / VPN. Closing it can lock you out or break users."
        read -rp "  Type the port number again to confirm : " conf; [[ "$conf" == "$p" ]] || { warn "Cancelled."; pause; return; }
    fi
    confirm "Remove allow rules for port $p?" || { pause; return; }
    ufw --force delete allow "$p/tcp" 2>&1 | sed 's/^/  /'; ufw --force delete allow "$p/udp" 2>&1 | sed 's/^/  /'; ufw --force delete allow "$p" 2>&1 | sed 's/^/  /'
    pause
}

fw_ip() {   # allow|deny
    local ip p
    draw_header_mini; echo -e "\n${W}  ${1^} an IP${N}\n"
    read -rp "  IP or CIDR : " ip; valid_ip "$ip" || { err "Invalid IP."; pause; return; }
    read -rp "  Port (empty = all ports) : " p
    [[ -z "$p" ]] || valid_port "$p" || { err "Invalid port."; pause; return; }
    if [[ "$1" == "deny" && "$ip" == "${SSH_CLIENT%% *}" ]]; then err "That is your own current IP - refused."; pause; return; fi
    if [[ -n "$p" ]]; then ufw "$1" from "$ip" to any port "$p"; else ufw "$1" from "$ip"; fi | sed 's/^/  /'
    pause
}

fw_delete() {
    local n
    draw_header_mini; echo -e "\n${W}  Delete a rule${N}\n"
    ufw status numbered | sed 's/^/  /'; echo
    read -rp "  Rule number : " n; [[ "$n" =~ ^[0-9]+$ ]] || { err "Invalid number."; pause; return; }
    ufw status numbered | grep -E "^\[ *$n\]" | sed 's/^/  Rule: /'
    confirm "Delete rule $n?" && ufw --force delete "$n" | sed 's/^/  /'
    pause
}

fw_toggle() {
    local sp
    draw_header_mini; echo -e "\n${W}  Enable / Disable firewall${N}\n"
    echo -e "  ${Y}Status:${N} $(ufw status | head -1)"
    if ufw status | grep -q inactive; then
        sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
        confirm "Enable UFW (SSH port $sp, 80, 443 stay open)?" && { ufw allow "${sp}/tcp" >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; ufw --force enable | sed 's/^/  /'; }
    else
        confirm "DISABLE the firewall (all ports become reachable)?" && ufw disable | sed 's/^/  /'
    fi
    pause
}

firewall_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  FIREWALL (UFW)${N}\n"
        echo -e "  ${G} 1)${N} Status                ${G} 2)${N} Rules (numbered)"
        echo -e "  ${G} 3)${N} Open port             ${G} 4)${N} Close port"
        echo -e "  ${G} 5)${N} Allow IP              ${G} 6)${N} Block IP"
        echo -e "  ${G} 7)${N} Delete rule by number ${G} 8)${N} Enable / Disable"
        echo -e "  ${G} 9)${N} Listening ports"
        echo -e "  ${R} 0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) draw_header_mini; echo; ufw status verbose | sed 's/^/  /'; pause ;;
            2) draw_header_mini; echo; ufw status numbered | sed 's/^/  /'; pause ;;
            3) fw_open ;; 4) fw_close ;; 5) fw_ip allow ;; 6) fw_ip deny ;;
            7) fw_delete ;; 8) fw_toggle ;; 9) sec_ports ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# --------------------------------- LOGS -------------------------------------
log_lines() { ask_num "Lines to show" 40 5 500 || return 1; LINES_N="$NUM"; }

logs_search() {
    local q src
    draw_header_mini; echo -e "\n${W}  Search logs${N}\n"
    read -rp "  Text to search : " q; [[ -n "$q" ]] || { pause; return; }
    echo -e "  ${G}1)${N} System  ${G}2)${N} SSH  ${G}3)${N} Xray  ${G}4)${N} Nginx error log"
    read -rp "  In which log? " src
    echo
    case "$src" in
        1) journalctl --no-pager -n 5000 -o short 2>/dev/null | grep -iF -- "$q" | tail -40 ;;
        2) journalctl -u ssh -u sshd --no-pager -n 5000 -o short 2>/dev/null | grep -iF -- "$q" | tail -40 ;;
        3) journalctl -u xray --no-pager -n 5000 -o short 2>/dev/null | grep -iF -- "$q" | tail -40 ;;
        4) grep -iF -- "$q" /var/log/nginx/error.log 2>/dev/null | tail -40 ;;
        *) warn "Invalid option" ;;
    esac | cut -c1-160 | sed 's/^/  /'
    pause
}

logs_live() {
    local src
    draw_header_mini; echo -e "\n${W}  Live logs  (Ctrl+C to stop)${N}\n"
    echo -e "  ${G}1)${N} System  ${G}2)${N} SSH  ${G}3)${N} Xray  ${G}4)${N} Nginx"
    read -rp "  Which log? " src
    trap '' INT
    case "$src" in
        1) ( trap - INT; exec journalctl -f -n 20 --no-pager ) ;;
        2) ( trap - INT; exec journalctl -f -n 20 --no-pager -u ssh -u sshd ) ;;
        3) ( trap - INT; exec journalctl -f -n 20 --no-pager -u xray ) ;;
        4) ( trap - INT; exec tail -n 20 -F /var/log/nginx/error.log /var/log/nginx/access.log ) ;;
        *) warn "Invalid option" ;;
    esac
    trap - INT
    pause
}

logs_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  LOGS${N}\n"
        echo -e "  ${G} 1)${N} System logs           ${G} 2)${N} SSH logs"
        echo -e "  ${G} 3)${N} Authentication logs   ${G} 4)${N} Service errors"
        echo -e "  ${G} 5)${N} Search in logs        ${G} 6)${N} Recent events"
        echo -e "  ${G} 7)${N} Live logs             ${G} 8)${N} Xray logs"
        echo -e "  ${G} 9)${N} Nginx error log       ${G}10)${N} Installer log"
        echo -e "  ${R} 0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) log_lines && { echo; journalctl --no-pager -n "$LINES_N" -o short 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            2) log_lines && { echo; journalctl -u ssh -u sshd --no-pager -n "$LINES_N" -o short 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            3) log_lines && { echo; auth_lines | tail -n "$LINES_N" | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            4) draw_header_mini; echo -e "\n${W}  Failed units${N}\n"; systemctl --failed --no-pager 2>/dev/null | sed 's/^/  /'
               echo -e "\n${W}  Recent errors${N}\n"; journalctl -p err --no-pager -n 25 -o short 2>/dev/null | cut -c1-150 | sed 's/^/  /'; pause ;;
            5) logs_search ;;
            6) log_lines && { echo; journalctl --no-pager -n "$LINES_N" -o short-precise 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            7) logs_live ;;
            8) log_lines && { echo; journalctl -u xray --no-pager -n "$LINES_N" -o short 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            9) log_lines && { echo; tail -n "$LINES_N" /var/log/nginx/error.log 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            10) log_lines && { echo; tail -n "$LINES_N" "$LOG_FILE" 2>/dev/null | cut -c1-150 | sed 's/^/  /'; }; pause ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ------------------------------ SERVER TOOLS --------------------------------
SVC_LIST="xray nginx ssh eyad-ws-ssh eyad-limiter fail2ban"

tools_restart() {
    local c s
    draw_header_mini; echo -e "\n${W}  Restart services${N}\n"
    echo -e "  ${G}1)${N} Xray  ${G}2)${N} Nginx  ${G}3)${N} SSH  ${G}4)${N} SSH-WS bridge  ${G}5)${N} All EYAD services"
    read -rp "  Select: " c
    case "$c" in
        1) s="xray" ;; 2) s="nginx" ;; 3) s="ssh" ;; 4) s="eyad-ws-ssh" ;;
        5) s="xray nginx eyad-ws-ssh eyad-limiter" ;;
        *) warn "Invalid option"; pause; return ;;
    esac
    if [[ "$s" == "nginx" ]] && ! nginx -t >/dev/null 2>&1; then err "nginx config test failed - not restarting."; pause; return; fi
    if [[ "$s" == "ssh" ]] && ! sshd -t >/dev/null 2>&1; then err "sshd config test failed - not restarting."; pause; return; fi
    for c in $s; do
        if systemctl restart "$c" 2>/dev/null; then ok "$c restarted"; else err "$c failed to restart"; fi
    done
    pause
}

tools_update() {
    draw_header_mini; echo -e "\n${W}  Update Ubuntu packages${N}\n"
    info "apt update..."; apt-get update -y >>"$LOG_FILE" 2>&1
    echo -e "  ${Y}Upgradable:${N} $(apt list --upgradable 2>/dev/null | grep -vc '^Listing')"
    confirm "Run apt upgrade now?" || { pause; return; }
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get upgrade -y -o Dpkg::Options::="--force-confold" 2>&1 | tail -5 | sed 's/^/  /'
    [[ -f /var/run/reboot-required ]] && warn "Reboot recommended."
    pause
}

tools_health() {
    local s v bad=0 d m
    draw_header_mini; echo -e "\n${W}  Server health check${N}\n"
    for s in $SVC_LIST; do
        if systemctl is-active --quiet "$s" 2>/dev/null; then echo -e "  ${G}[OK]${N}   service $s"
        else echo -e "  ${R}[FAIL]${N} service $s"; bad=$((bad+1)); fi
    done
    xray run -test -c "$XRAY_CONF" >/dev/null 2>&1 && echo -e "  ${G}[OK]${N}   xray config valid" || { echo -e "  ${R}[FAIL]${N} xray config invalid"; bad=$((bad+1)); }
    nginx -t >/dev/null 2>&1 && echo -e "  ${G}[OK]${N}   nginx config valid" || { echo -e "  ${R}[FAIL]${N} nginx config invalid"; bad=$((bad+1)); }
    for s in 22 80 443; do
        if ss -Htln "( sport = :$s )" | grep -q .; then echo -e "  ${G}[OK]${N}   port $s listening"; else echo -e "  ${R}[FAIL]${N} port $s not listening"; bad=$((bad+1)); fi
    done
    d="$(df / | awk 'NR==2{gsub("%","",$5); print $5}')"; m="$(free | awk '/^Mem:/{printf "%.0f", $3*100/$2}')"
    (( d > 90 )) && { echo -e "  ${R}[WARN]${N} disk ${d}% full"; bad=$((bad+1)); } || echo -e "  ${G}[OK]${N}   disk ${d}%"
    (( m > 90 )) && { echo -e "  ${R}[WARN]${N} RAM ${m}%"; bad=$((bad+1)); } || echo -e "  ${G}[OK]${N}   RAM ${m}%"
    has_tls && echo -e "  ${G}[OK]${N}   SSL certificate present" || echo -e "  ${Y}[--]${N}   no SSL certificate"
    echo; [[ $bad -eq 0 ]] && ok "All checks passed." || warn "$bad problem(s) found."
    pause
}

tools_ports() {
    local p
    draw_header_mini; echo -e "\n${W}  Check a port${N}\n"
    read -rp "  Port : " p; valid_port "$p" || { err "Invalid port."; pause; return; }
    echo -e "  ${Y}Listening:${N}"; ss -tulpn 2>/dev/null | grep -E ":$p\b" | awk '{print "    "$1, $5, $7}'
    [[ -z "$(ss -tulpn 2>/dev/null | grep -E ":$p\b")" ]] && echo "    nothing listens on $p"
    echo -e "  ${Y}Firewall :${N} $(ufw status 2>/dev/null | grep -E "^$p(/| )" | head -2 | tr '\n' ' ')"
    timeout 3 bash -c "</dev/tcp/127.0.0.1/$p" 2>/dev/null && ok "Local connection OK." || warn "Local connection failed."
    pause
}

tools_dns() {
    local d
    draw_header_mini; echo -e "\n${W}  Check DNS${N}\n"
    read -rp "  Domain [$(get_domain)] : " d; d="${d:-$(get_domain)}"; d="${d,,}"
    check_domain_dns "$d"
    pause
}

tools_ssl() {
    local d
    draw_header_mini; echo -e "\n${W}  Check SSL${N}\n"
    d="$(get_domain)"; [[ -z "$d" ]] && { err "No main domain set."; pause; return; }
    echo | timeout 8 openssl s_client -servername "$d" -connect "${d}:443" 2>/dev/null | openssl x509 -noout -subject -issuer -dates 2>/dev/null | sed 's/^/  /' \
        || err "TLS handshake failed."
    pause
}

tools_clean() {
    draw_header_mini; echo -e "\n${W}  Clean temporary files${N}\n"
    echo -e "  Will: apt clean, remove unused packages, vacuum journal to 7 days,"
    echo -e "        delete /tmp files older than 7 days, remove old rotated logs."
    echo -e "  ${Y}Disk before:${N} $(df -h / | awk 'NR==2{print $3" used"}')"
    confirm "Proceed?" || { pause; return; }
    apt-get clean >/dev/null 2>&1; apt-get autoremove -y >/dev/null 2>&1
    journalctl --vacuum-time=7d >/dev/null 2>&1
    find /tmp -xdev -type f -mtime +7 -delete 2>/dev/null
    find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' \) -mtime +14 -delete 2>/dev/null
    echo -e "  ${Y}Disk after :${N} $(df -h / | awk 'NR==2{print $3" used"}')"; ok "Cleaned."
    pause
}

tools_services() {
    local s a
    draw_header_mini; echo -e "\n${W}  Manage system services${N}\n"
    for s in $SVC_LIST ufw cron certbot.timer; do printf "  %-16s %s\n" "$s" "$(systemctl is-active "$s" 2>/dev/null)"; done
    echo; read -rp "  Service name (empty = back) : " s; [[ -z "$s" ]] && return
    [[ "$s" =~ ^[A-Za-z0-9@._-]+$ ]] || { err "Invalid name."; pause; return; }
    systemctl cat "$s" >/dev/null 2>&1 || { err "Unknown service."; pause; return; }
    echo -e "  ${G}1)${N} start  ${G}2)${N} stop  ${G}3)${N} restart  ${G}4)${N} enable  ${G}5)${N} disable  ${G}6)${N} status"
    read -rp "  Action: " a
    case "$a" in
        1) systemctl start "$s" && ok "started" ;;
        2) confirm "Stop $s?" && systemctl stop "$s" && ok "stopped" ;;
        3) systemctl restart "$s" && ok "restarted" ;;
        4) systemctl enable "$s" >/dev/null 2>&1 && ok "enabled" ;;
        5) confirm "Disable $s?" && systemctl disable "$s" >/dev/null 2>&1 && ok "disabled" ;;
        6) systemctl status "$s" --no-pager -n 8 2>&1 | cut -c1-150 | sed 's/^/  /' ;;
        *) warn "Invalid option" ;;
    esac
    pause
}

tools_report() {
    local f s
    draw_header_mini; echo -e "\n${W}  Server report${N}\n"
    mkdir -p /root/eyad-reports; f="/root/eyad-reports/report-$(date +%F-%H%M).txt"
    {
        echo "EYAD TECH ${SCRIPT_VERSION} - server report - $(date)"
        echo "OS       : $(lsb_release -ds 2>/dev/null) / kernel $(uname -r)"
        echo "IP       : $(get_ip)   ISP: $SERVER_ISP   City: $SERVER_CITY"
        echo "Domain   : $(get_domain)   (extra: $(tr '\n' ' ' < "$APP_DIR/domains" 2>/dev/null))"
        echo "Uptime   : $(uptime -p)   Load: $(cut -d' ' -f1-3 /proc/loadavg)"
        echo "RAM      : $(free -m | awk '/^Mem:/{print $3"/"$2" MB"}')   Disk: $(df -h / | awk 'NR==2{print $3"/"$2" ("$5")"}')"
        echo; echo "Accounts : SSH=$(count_ssh) VMESS=$(count_xray vmess-ws) VLESS=$(count_xray vless-ws) TROJAN=$(count_xray trojan-ws) SS=$(count_xray ss-ws)"
        echo; echo "Services :"; for s in $SVC_LIST ufw certbot.timer; do printf "  %-16s %s\n" "$s" "$(systemctl is-active "$s" 2>/dev/null)"; done
        echo; echo "Listening ports:"; ss -tulpn 2>/dev/null | awk 'NR>1{print "  "$1, $5}'
        echo; echo "Firewall:"; ufw status 2>/dev/null | sed 's/^/  /'
        echo; echo "Certificates:"; for s in /etc/letsencrypt/live/*/cert.pem; do [[ -f "$s" ]] && echo "  $(basename "$(dirname "$s")"): $(openssl x509 -enddate -noout -in "$s")"; done
        echo; echo "Failed login attempts (top 5 IPs):"; fail_ips | head -5 | awk '{print "  "$1" "$2}'
    } > "$f"
    chmod 600 "$f"
    ok "Report saved: $f"
    confirm "Show it now?" && sed 's/^/  /' "$f"
    pause
}

tools_menu() {
    local c
    while true; do
        draw_header_mini
        echo -e "\n${W}  SERVER TOOLS${N}\n"
        echo -e "  ${G}1)${N} Restart services      ${G}2)${N} Update Ubuntu packages"
        echo -e "  ${G}3)${N} Check server health   ${G}4)${N} Check ports"
        echo -e "  ${G}5)${N} Check DNS             ${G}6)${N} Check SSL"
        echo -e "  ${G}7)${N} Clean temp files      ${G}8)${N} Manage system services"
        echo -e "  ${G}9)${N} Generate server report   ${G}10)${N} End-to-end self-test"
        echo -e "  ${G}11)${N} Repair / test V2Ray + Trojan"
        echo -e "  ${R}0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) tools_restart ;; 2) tools_update ;; 3) tools_health ;; 4) tools_ports ;;
            5) tools_dns ;; 6) tools_ssl ;; 7) tools_clean ;; 8) tools_services ;; 9) tools_report ;; 10) tools_selftest ;; 11) xray_repair_ui ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  V2 MODULE D : SERVER MESSAGE  /  EYAD TECH MENU  /  V2 SETUP
# ============================================================================
#  How the message reaches the client: it is the SSH login banner. HTTP Custom /
#  HTTP Injector show the SSH banner as "Server Message" as soon as the SSH
#  handshake with the server succeeds (the banner is sent by sshd itself).
#  VMess / VLESS / Trojan / Shadowsocks have no such channel in their protocols.

msg_apply_banner() {
    local tmp="$BANNER_CONF.new" u st
    mkdir -p "$MSG_DIR"
    {
        echo "# generated by EYAD TECH - do not edit by hand"
        if [[ -f "$MSG_DIR/global_on" && -s "$MSG_DIR/ssh_default.txt" ]]; then
            echo "Banner $MSG_DIR/ssh_default.txt"
        fi
        if [[ -s "$MSG_DIR/users.db" ]]; then
            while IFS='|' read -r u st; do
                [[ -n "$u" ]] || continue
                echo "Match User $u"
                if [[ "$st" == "on" && -s "$MSG_DIR/user_${u}.txt" ]]; then
                    echo "    Banner $MSG_DIR/user_${u}.txt"
                else
                    echo "    Banner none"
                fi
            done < "$MSG_DIR/users.db"
        fi
    } > "$tmp"
    if [[ "$(grep -cv '^#' "$tmp")" -eq 0 ]]; then
        rm -f "$tmp" "$BANNER_CONF"
    else
        mv -f "$tmp" "$BANNER_CONF"
    fi
    if ! sshd -t 2>>"$LOG_FILE"; then
        rm -f "$BANNER_CONF"; err "sshd rejected the banner config - removed it."; return 1
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
    return 0
}

msg_user_remove() {   # called when an SSH user is deleted
    local u="$1"
    rm -f "$MSG_DIR/user_${u}.txt"
    [[ -f "$MSG_DIR/users.db" ]] && sed -i "/^${u}|/d" "$MSG_DIR/users.db"
    msg_apply_banner >/dev/null 2>&1
}

msg_frame() {   # preview of a message file
    echo -e "  ${Y}┌──────────── Server Message ────────────${N}"
    sed 's/^/  │ /' "$1"
    echo -e "  ${Y}└────────────────────────────────────────${N}"
}

msg_set_global() {
    draw_header_mini; echo -e "\n${W}  Set / edit global SSH message${N}\n"
    [[ -s "$MSG_DIR/ssh_default.txt" ]] && { echo -e "  ${Y}Current:${N}"; msg_frame "$MSG_DIR/ssh_default.txt"; echo; }
    read_multiline
    [[ -z "${REPLY_TEXT//[[:space:]]/}" ]] && { warn "Empty message - nothing changed."; pause; return; }
    (( ${#REPLY_TEXT} > 8000 )) && { err "Message too long (max ~8000 characters)."; pause; return; }
    printf '%s' "$REPLY_TEXT" > "$MSG_DIR/ssh_default.txt"; chmod 644 "$MSG_DIR/ssh_default.txt"
    touch "$MSG_DIR/global_on"
    msg_apply_banner && { ok "Message saved and ENABLED."; msg_frame "$MSG_DIR/ssh_default.txt"; }
    pause
}

msg_set_user() {
    local u
    draw_header_mini; echo -e "\n${W}  Per-account SSH message${N}\n"
    ssh_list_inline
    read -rp "  Username : " u
    if ! { valid_name "$u" && ssh_is_managed "$u"; }; then err "User not found or protected."; pause; return; fi
    echo -e "  ${G}1)${N} Set / edit message  ${G}2)${N} Remove message  ${G}3)${N} Turn on  ${G}4)${N} Turn off (no message for this user)"
    read -rp "  Select: " c
    touch "$MSG_DIR/users.db"
    case "$c" in
        1) read_multiline
           [[ -z "${REPLY_TEXT//[[:space:]]/}" ]] && { warn "Empty message - nothing changed."; pause; return; }
           printf '%s' "$REPLY_TEXT" > "$MSG_DIR/user_${u}.txt"; chmod 644 "$MSG_DIR/user_${u}.txt"
           sed -i "/^${u}|/d" "$MSG_DIR/users.db"; echo "${u}|on" >> "$MSG_DIR/users.db"
           msg_apply_banner && ok "Message set for $u." ;;
        2) msg_user_remove "$u"; ok "Message removed for $u." ;;
        3) [[ -s "$MSG_DIR/user_${u}.txt" ]] || { err "$u has no custom message."; pause; return; }
           sed -i "/^${u}|/d" "$MSG_DIR/users.db"; echo "${u}|on" >> "$MSG_DIR/users.db"; msg_apply_banner && ok "On." ;;
        4) sed -i "/^${u}|/d" "$MSG_DIR/users.db"; echo "${u}|off" >> "$MSG_DIR/users.db"; msg_apply_banner && ok "$u will see no message." ;;
        *) warn "Invalid option" ;;
    esac
    pause
}

msg_view() {
    local u st f
    draw_header_mini; echo -e "\n${W}  Messages${N}\n"
    echo -e "  ${Y}Global SSH message:${N} $([[ -f "$MSG_DIR/global_on" ]] && echo ENABLED || echo disabled)"
    if [[ -s "$MSG_DIR/ssh_default.txt" ]]; then msg_frame "$MSG_DIR/ssh_default.txt"; else echo "  (none)"; fi
    if [[ -s "$MSG_DIR/users.db" ]]; then
        echo; echo -e "  ${Y}Per-account:${N}"
        while IFS='|' read -r u st; do
            echo -e "  ${G}$u${N} [$st]"; [[ -s "$MSG_DIR/user_${u}.txt" ]] && msg_frame "$MSG_DIR/user_${u}.txt"
        done < "$MSG_DIR/users.db"
    fi
    for f in vmess vless trojan ss; do
        [[ -s "$MSG_DIR/proto_${f}.txt" ]] && { echo; echo -e "  ${Y}${f^^} note (added to exported accounts):${N}"; msg_frame "$MSG_DIR/proto_${f}.txt"; }
    done
    pause
}

msg_toggle() {
    draw_header_mini; echo -e "\n${W}  Enable / disable global message${N}\n"
    [[ -s "$MSG_DIR/ssh_default.txt" ]] || { err "No global message set yet."; pause; return; }
    if [[ -f "$MSG_DIR/global_on" ]]; then rm -f "$MSG_DIR/global_on"; msg_apply_banner && ok "Global message DISABLED."
    else touch "$MSG_DIR/global_on"; msg_apply_banner && ok "Global message ENABLED."; fi
    pause
}

msg_delete_global() {
    draw_header_mini; echo -e "\n${W}  Delete global message${N}\n"
    [[ -s "$MSG_DIR/ssh_default.txt" ]] || { warn "Nothing to delete."; pause; return; }
    confirm "Delete the global message?" || { pause; return; }
    rm -f "$MSG_DIR/ssh_default.txt" "$MSG_DIR/global_on"; msg_apply_banner && ok "Deleted."
    pause
}

msg_test() {
    local sp out u="eyad-msg-test"
    draw_header_mini; echo -e "\n${W}  Test: what an SSH client receives${N}\n"
    command -v ssh >/dev/null 2>&1 || { err "ssh client not installed."; pause; return; }
    sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
    echo -e "  ${Y}Connecting to 127.0.0.1:$sp as '$u' (auth will fail on purpose)...${N}\n"
    out="$(ssh -o PreferredAuthentications=none -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
               -o ConnectTimeout=6 -p "$sp" "${u}@127.0.0.1" true 2>&1 | grep -v -E '^Warning: Permanently|Permission denied|^$' )"
    if [[ -n "$out" ]]; then
        echo -e "  ${Y}┌──────────── received banner ───────────${N}"; sed 's/^/  │ /' <<<"$out"
        echo -e "  ${Y}└────────────────────────────────────────${N}"; ok "The server sends this message."
    else
        warn "No banner received. Is the global message enabled?"
    fi
    echo; echo -e "  ${C}Real test:${N} connect with HTTP Custom - the text appears in its log/Server Message."
    pause
}

msg_proto_note() {
    local p
    draw_header_mini; echo -e "\n${W}  Notes for VMess / VLESS / Trojan / Shadowsocks${N}\n"
    echo -e "  ${Y}These protocols cannot push a message to the app.${N}"
    echo -e "  The note is added to every exported account file / QR page instead.\n"
    echo -e "  ${G}1)${N} VMess  ${G}2)${N} VLESS  ${G}3)${N} Trojan  ${G}4)${N} Shadowsocks"
    read -rp "  Protocol: " p
    case "$p" in 1) p=vmess ;; 2) p=vless ;; 3) p=trojan ;; 4) p=ss ;; *) warn "Invalid option"; pause; return ;; esac
    echo -e "  ${G}1)${N} Set / edit   ${G}2)${N} Delete"
    read -rp "  Select: " c
    case "$c" in
        1) read_multiline
           [[ -z "${REPLY_TEXT//[[:space:]]/}" ]] && { warn "Empty."; pause; return; }
           printf '%s' "$REPLY_TEXT" > "$MSG_DIR/proto_${p}.txt"; chmod 644 "$MSG_DIR/proto_${p}.txt"; ok "Saved." ;;
        2) rm -f "$MSG_DIR/proto_${p}.txt"; ok "Deleted." ;;
    esac
    pause
}

msg_menu() {
    local c
    mkdir -p "$MSG_DIR"
    while true; do
        draw_header_mini
        echo -e "\n${W}  SERVER MESSAGE${N}"
        echo -e "  ${C}Shown by HTTP Custom / HTTP Injector right after a successful SSH connection.${N}\n"
        echo -e "  ${Y}Global:${N} $([[ -f "$MSG_DIR/global_on" && -s "$MSG_DIR/ssh_default.txt" ]] && echo ENABLED || echo off)\n"
        echo -e "  ${G}1)${N} Set / edit global message      ${G}2)${N} Per-account message"
        echo -e "  ${G}3)${N} View messages                  ${G}4)${N} Enable / disable global"
        echo -e "  ${G}5)${N} Delete global message          ${G}6)${N} Preview / test"
        echo -e "  ${G}7)${N} Notes for VMess/VLESS/Trojan/SS"
        echo -e "  ${R}0)${N} Back"; echo
        read -rp "  Select: " c
        case "$c" in
            1) msg_set_global ;; 2) msg_set_user ;; 3) msg_view ;; 4) msg_toggle ;;
            5) msg_delete_global ;; 6) msg_test ;; 7) msg_proto_note ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ------------------------------ EYAD TECH MENU ------------------------------
eyad_menu() {
    local c i
    local -a items=("SSH" "VMESS" "VLESS" "TROJAN" "SHADOWSOCKS" "DOMAIN & SSL" "SYSTEM MONITOR" "SECURITY" "BACKUP & RESTORE" "FIREWALL" "LOGS" "SERVER TOOLS" "SERVER MESSAGE" "BACK TO MAIN MENU")
    while true; do
        draw_header_mini
        echo -e "\n${W}  EYAD TECH  ${G}${SCRIPT_VERSION}${N}\n"
        for i in "${!items[@]}"; do printf "  ${G}%2s.${N} %s\n" "$((i+1))" "${items[$i]}"; done
        echo -e "\n  ${Y}(0 = back to main menu)${N}"
        read -rp "$(echo -e "  ${G}Select [ 1 - 14 ] : ${N}")" c
        case "$c" in
            1) ssh_menu ;;
            2) xray_menu vmess  "VMess" ;;
            3) xray_menu vless  "VLESS" ;;
            4) xray_menu trojan "Trojan" ;;
            5) xray_menu ss     "Shadowsocks" ;;
            6) domain_menu ;;
            7) monitor_menu ;;
            8) security_menu ;;
            9) backup_menu ;;
            10) firewall_menu ;;
            11) logs_menu ;;
            12) tools_menu ;;
            13) msg_menu ;;
            14|0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# V2 background pieces (used by the installer and the updater)
setup_v2_components() {
    mkdir -p "$MSG_DIR" "$EXPORT_DIR" "$BACKUP_DIR"
    chmod 700 "$EXPORT_DIR" "$BACKUP_DIR"
    touch "$DB_FILE" "$LIMIT_DB"; touch "$SUSP_DB"; chmod 600 "$SUSP_DB"
    xray_enable_stats || true
    setup_ssh_limiter || true
    msg_apply_banner || true
    return 0
}


# ============================================================================
#  V2 MODULE E : END-TO-END SELF-TEST  (menu --selftest  or  SERVER TOOLS -> 10)
# ============================================================================
ws_probe() {   # ws_probe <host> <port> <tls|plain> <sni/host> <path>
    python3 - "$@" <<'PYEOF'
import sys, socket, ssl
host, port, mode, sni, path = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
try:
    s = socket.create_connection((host, port), timeout=6)
    if mode == "tls":
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        s = ctx.wrap_socket(s, server_hostname=sni)
    s.settimeout(6)
    req = "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n" % (path, sni)
    s.sendall(req.encode())
    data = b""
    while b"\r\n\r\n" not in data:
        d = s.recv(4096)
        if not d:
            break
        data += d
    head = data.split(b"\r\n")[0].decode(errors="replace")
    rest = data.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in data else b""
    if not head.startswith("HTTP/1.1 101"):
        print("FAIL (%s)" % head)
        sys.exit(1)
    if not rest.startswith(b"SSH-"):
        rest += s.recv(256)
    if rest.startswith(b"SSH-"):
        print("OK  (101 + %s)" % rest.split(b"\r\n")[0].decode(errors="replace"))
        sys.exit(0)
    print("FAIL (101 but no SSH banner)")
    sys.exit(1)
except Exception as e:
    print("FAIL (%s)" % e)
    sys.exit(1)
PYEOF
}

selftest_run() {
    local bad=0 host spec port mode path r d ip a
    host="$(get_host)"; ip="$(get_ip)"
    echo -e "${W}EYAD TECH self-test  ${SCRIPT_BUILD}   host: ${host}  ip: ${ip}${N}"
    echo
    for spec in xray nginx ssh eyad-ws-ssh eyad-limiter; do
        if systemctl is-active --quiet "$spec" 2>/dev/null; then echo -e "  ${G}[OK]${N}   service $spec"
        else echo -e "  ${R}[FAIL]${N} service $spec"; bad=$((bad+1)); fi
    done
    xray run -test -c "$XRAY_CONF" >/dev/null 2>&1 && echo -e "  ${G}[OK]${N}   xray config valid" || { echo -e "  ${R}[FAIL]${N} xray config"; bad=$((bad+1)); }
    nginx -t >/dev/null 2>&1 && echo -e "  ${G}[OK]${N}   nginx config valid" || { echo -e "  ${R}[FAIL]${N} nginx config"; bad=$((bad+1)); }
    echo -e "\n  ${W}Listening ports:${N} $(ss -Htln | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')"
    for port in 80 443 8080 8880 2052 2082 2086 2095; do
        ss -Htln "( sport = :$port )" | grep -q . || { echo -e "  ${R}[FAIL]${N} nothing listens on $port"; [[ $port == 80 || $port == 8080 ]] && bad=$((bad+1)); }
    done
    echo -e "\n  ${W}SSH over WebSocket (Nginx -> bridge -> sshd):${N}"
    r="$(ws_probe 127.0.0.1 "$PORT_SSHWS" plain "$host" /)"; echo -e "  bridge direct      : $r"; [[ "$r" == OK* ]] || bad=$((bad+1))
    for spec in "80:plain:/" "80:plain:/ssh-ws" "8080:plain:/" "443:tls:/" "443:tls:/ssh-ws"; do
        IFS=: read -r port mode path <<<"$spec"
        if [[ "$mode" == "tls" ]] && ! has_tls; then echo -e "  port $port $path : ${Y}skipped (no SSL yet)${N}"; continue; fi
        r="$(ws_probe 127.0.0.1 "$port" "$mode" "$host" "$path")"
        printf "  port %-4s %-8s: %s\n" "$port" "$path" "$r"; [[ "$r" == OK* ]] || bad=$((bad+1))
    done
    echo -e "\n  ${W}V2Ray / Trojan (Nginx -> Xray):${N}"
    proto_probe_all; bad=$((bad+$?))
    echo -e "\n  ${W}Domain / Cloudflare:${N}"
    d="$(get_domain)"
    if [[ -z "$d" ]]; then echo -e "  ${Y}no domain set${N}"
    else
        a="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9.]+$' | head -1)"
        if [[ "$a" == "$ip" ]]; then echo -e "  ${G}[OK]${N}   $d -> this server (DNS only)"
        elif [[ -n "$a" ]] && is_cf_ip "$a"; then echo -e "  ${Y}[CF]${N}   $d is proxied by Cloudflare ($a)"
        else echo -e "  ${R}[FAIL]${N} $d resolves to ${a:-nothing}"; fi
    fi
    echo; if [[ $bad -eq 0 ]]; then echo -e "${G}ALL CHECKS PASSED${N}"; else echo -e "${R}${bad} CHECK(S) FAILED${N}  - send this screen to Claude"; fi
    return $bad
}

tools_selftest() {
    draw_header_mini; echo
    selftest_run
    pause
}


# ============================================================================
#  V2 MODULE F : V2RAY / TROJAN CHECK + REPAIR
# ============================================================================
proto_path() { case "$1" in vless) echo /vless ;; vmess) echo /vmess ;; trojan) echo /trojan ;; ss) echo /ss ;; esac; }
proto_port() { case "$1" in vless) echo "$PORT_VLESS" ;; vmess) echo "$PORT_VMESS" ;; trojan) echo "$PORT_TROJAN" ;; ss) echo "$PORT_SS" ;; esac; }

ws_upgrade_probe() {   # ws_upgrade_probe <host> <port> <tls|plain> <sni/host> <path>  -> "OK ..." / "FAIL ..."
    python3 - "$@" <<'PYEOF'
import sys, socket, ssl, os, base64
host, port, mode, sni, path = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
try:
    s = socket.create_connection((host, port), timeout=6)
    if mode == "tls":
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        s = ctx.wrap_socket(s, server_hostname=sni)
    s.settimeout(6)
    key = base64.b64encode(os.urandom(16)).decode()
    req = ("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n") % (path, sni, key)
    s.sendall(req.encode())
    data = b""
    while b"\r\n" not in data:
        d = s.recv(4096)
        if not d:
            break
        data += d
    head = data.split(b"\r\n")[0].decode(errors="replace")
    if head.startswith("HTTP/1.1 101"):
        print("OK  (101 Switching Protocols)")
        sys.exit(0)
    print("FAIL (%s)" % (head or "no answer"))
    sys.exit(1)
except Exception as e:
    print("FAIL (%s)" % e)
    sys.exit(1)
PYEOF
}

proto_probe_all() {   # prints a table, returns the number of failed checks
    local p r bad=0 host; host="$(get_host)"
    for p in vless vmess trojan ss; do
        r="$(ws_upgrade_probe 127.0.0.1 "$(proto_port "$p")" plain "$host" "$(proto_path "$p")")"
        printf "  %-7s xray (local %-5s): %s\n" "$p" "$(proto_port "$p")" "$r"; [[ "$r" == OK* ]] || bad=$((bad+1))
        if has_tls; then
            r="$(ws_upgrade_probe 127.0.0.1 443 tls "$host" "$(proto_path "$p")")"
            printf "  %-7s port 443 TLS       : %s\n" "$p" "$r"; [[ "$r" == OK* ]] || bad=$((bad+1))
        else
            printf "  %-7s port 443 TLS       : ${Y}skipped (no SSL yet)${N}\n" "$p"
        fi
        if [[ "$p" != "trojan" ]]; then
            r="$(ws_upgrade_probe 127.0.0.1 80 plain "$host" "$(proto_path "$p")")"
            printf "  %-7s port 80  plain     : %s\n" "$p" "$r"; [[ "$r" == OK* ]] || bad=$((bad+1))
        fi
    done
    return $bad
}

# make sure the four inbounds exist with the right port / path (users are never touched)
xray_fix_inbounds() {
    local proto tag port path pn settings
    for proto in vless vmess trojan ss; do
        tag="${proto}-ws"; port="$(proto_port "$proto")"; path="$(proto_path "$proto")"
        case "$proto" in
            vless)  pn=vless;       settings='{"clients":[],"decryption":"none"}' ;;
            vmess)  pn=vmess;       settings='{"clients":[]}' ;;
            trojan) pn=trojan;      settings='{"clients":[]}' ;;
            ss)     pn=shadowsocks; settings='{"clients":[],"network":"tcp,udp"}' ;;
        esac
        if jq -e --arg t "$tag" --argjson p "$port" --arg path "$path" \
              '.inbounds[] | select(.tag==$t and .port==$p and .listen=="127.0.0.1" and .streamSettings.network=="ws" and .streamSettings.wsSettings.path==$path)' \
              "$XRAY_CONF" >/dev/null 2>&1; then continue; fi
        echo "fixing inbound $tag"
        xray_edit --arg t "$tag" --argjson p "$port" --arg pr "$pn" --argjson s "$settings" --arg path "$path" '
            if ([.inbounds[] | select(.tag==$t)] | length) == 0 then
                .inbounds += [{tag:$t, listen:"127.0.0.1", port:$p, protocol:$pr, settings:$s,
                               streamSettings:{network:"ws", wsSettings:{path:$path}}}]
            else
                (.inbounds[] | select(.tag==$t)) |= (.listen="127.0.0.1" | .port=$p |
                    .streamSettings.network="ws" | .streamSettings.wsSettings.path=$path)
            end' || return 1
    done
}

# non-interactive: validate/repair Xray, rewrite Nginx (80 + 443), restart, report
xray_repair_core() {
    local out orig
    [[ -f "$XRAY_CONF" ]] || { err "No Xray config at $XRAY_CONF"; return 1; }
    orig="$(mktemp)"; cp -f "$XRAY_CONF" "$orig"
    xray_fix_inbounds
    if ! out="$(xray run -test -c "$XRAY_CONF" 2>&1)"; then
        echo "$out" | tail -6
        warn "Xray config is invalid - removing the stats/API block and retrying"
        xray_edit 'del(.stats, .api, .policy, .routing) | .inbounds |= map(select(.tag != "api"))' || true
        if ! out="$(xray run -test -c "$XRAY_CONF" 2>&1)"; then
            echo "$out" | tail -6
            cp -f "$orig" "$XRAY_CONF"; rm -f "$orig"
            err "Xray config still invalid (original left untouched)."; return 1
        fi
        warn "Traffic stats were disabled to get Xray working again."
    fi
    rm -f "$orig"
    systemctl enable xray >/dev/null 2>&1
    systemctl restart xray; sleep 1
    if ! systemctl is-active --quiet xray; then
        err "Xray is not running:"; journalctl -u xray -n 6 --no-pager 2>/dev/null | tail -6; return 1
    fi
    refresh_nginx || { err "Nginx update failed"; return 1; }
    systemctl is-active --quiet nginx || systemctl restart nginx
    ss -Htln "( sport = :$PORT_TROJAN )" | grep -q . || { err "Trojan inbound is not listening on $PORT_TROJAN"; return 1; }
    ok "Xray + Nginx are consistent (users kept)."
    return 0
}

xray_repair_ui() {
    local rc
    draw_header_mini; echo -e "\n${W}  Repair / test V2Ray + Trojan${N}\n"
    echo -e "  Re-checks Xray (4 inbounds), rewrites Nginx (80 + 443) and tests every protocol."
    echo -e "  Your accounts are not changed.\n"
    confirm "Continue?" || { pause; return; }
    : >> "$LOG_FILE"
    xray_repair_core; rc=$?
    echo; echo -e "  ${W}Protocol test (Nginx -> Xray):${N}"
    proto_probe_all
    echo
    if has_tls; then
        ok "Use the TLS links (port 443). Trojan only works on 443 with TLS."
    else
        warn "No SSL certificate: set a domain first (DOMAIN & SSL). Trojan needs it."
    fi
    [[ $rc -ne 0 ]] && warn "Repair reported a problem - details: $LOG_FILE"
    pause
}

xray_connections() {   # proto label
    local proto="$1" port n a b
    port="$(proto_port "$proto")"
    draw_header_mini; echo -e "\n${W}  $2 connections${N}\n"
    n="$(ss -Htn state established "( sport = :$port )" 2>/dev/null | wc -l)"
    a="$(ss -Htn state established '( sport = :443 )' 2>/dev/null | wc -l)"
    b="$(ss -Htn state established '( sport = :80 )' 2>/dev/null | wc -l)"
    echo -e "  ${Y}Active $2 tunnels   :${N} ${G}${n}${N}"
    echo -e "  ${Y}All clients on 443    :${N} ${G}${a}${N}"
    echo -e "  ${Y}All clients on 80     :${N} ${G}${b}${N}"
    echo -e "\n  ${W}Note:${N} Xray has no per-user connection cap. Use 'Suspend / Resume' to cut a user off."
    pause
}


main "$@"
