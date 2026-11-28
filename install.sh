#!/bin/bash
# ============================================================================
#  EYAD TECH - VPN Manager (SSH / VLESS / VMess / Trojan / Shadowsocks)
#  Supported: Ubuntu 20.04 / 22.04 (Debian 10+ also works)
#  Usage    : bash <(curl -sL https://raw.githubusercontent.com/USER/REPO/main/install.sh)
#  After install, type:  menu
# ============================================================================

# >>> غيّر هذا الرابط إلى رابط الملف الخام (RAW) في GitHub الخاص بك <<<
SCRIPT_URL="https://raw.githubusercontent.com/abdessamadzlmadofisyale-cell/eyadtech/main/install.sh"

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

# proto -> local port / ws path (Nginx proxies these on 80/443)
PORT_VLESS=10001; PORT_VMESS=10002; PORT_TROJAN=10003; PORT_SS=10004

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
        *) err "Unsupported OS. Use Ubuntu 20.04/22.04 or Debian."; exit 1 ;;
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

get_ip() {
    if [[ -z "$SERVER_IP" ]]; then
        SERVER_IP="$(curl -s4 --max-time 6 ifconfig.me 2>/dev/null)"
        [[ -z "$SERVER_IP" ]] && SERVER_IP="$(curl -s4 --max-time 6 api.ipify.org 2>/dev/null)"
        [[ -z "$SERVER_IP" ]] && SERVER_IP="Unknown"
    fi
    echo "$SERVER_IP"
}

get_domain() { [[ -s "$DOMAIN_FILE" ]] && tr -d '[:space:]' < "$DOMAIN_FILE"; }

has_tls() {
    local d; d="$(get_domain)"
    [[ -n "$d" && -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]
}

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

# $1 = server_name (domain or "_")
write_nginx_conf() {
    local sn="${1:-_}" p
    rm -f /etc/nginx/sites-enabled/default
    {
        echo "server {"
        echo "    listen 80;"
        echo "    listen [::]:80;"
        echo "    server_name $sn;"
        echo '    location / { default_type text/plain; return 200 "EYAD TECH\n"; }'
        for p in "vless:$PORT_VLESS" "vmess:$PORT_VMESS" "trojan:$PORT_TROJAN" "ss:$PORT_SS"; do
            printf '    location /%s {\n        proxy_pass http://127.0.0.1:%s;\n        proxy_http_version 1.1;\n        proxy_set_header Upgrade $http_upgrade;\n        proxy_set_header Connection "upgrade";\n        proxy_set_header Host $host;\n        proxy_set_header X-Real-IP $remote_addr;\n        proxy_read_timeout 86400s;\n        proxy_send_timeout 86400s;\n        proxy_buffering off;\n    }\n' "${p%%:*}" "${p##*:}"
        done
        echo "}"
    } > "$NGINX_CONF"
    nginx -t && systemctl enable nginx && systemctl restart nginx
}

setup_firewall() {
    local sp p
    sp="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; sp="${sp:-22}"
    ufw allow "${sp}/tcp"
    for p in 22 80 443 8080 10000; do ufw allow "${p}/tcp"; done
    ufw --force enable
}

install_shortcut() {
    if [[ -f "$0" && "$0" != /dev/fd/* && "$0" != /proc/* ]]; then
        cp -f "$0" /usr/local/bin/menu
    else
        curl -fsSL "$SCRIPT_URL" -o /usr/local/bin/menu || return 1
    fi
    chmod +x /usr/local/bin/menu
    echo '0 0 * * * root /usr/local/bin/menu --cleanup >/dev/null 2>&1' > /etc/cron.d/eyadtech
}

full_install() {
    clear
    echo -e "${C}╔══════════════════════════════════════════════════════╗${N}"
    echo -e "${C}║${W}              EYAD TECH  -  INSTALLER                 ${C}║${N}"
    echo -e "${C}╚══════════════════════════════════════════════════════╝${N}"
    : > "$LOG_FILE"
    run_step "Updating system & installing packages" install_packages || return 1
    run_step "Installing Xray-core"                  install_xray     || return 1
    run_step "Configuring SSH (password login)"      configure_ssh    || return 1
    run_step "Writing Xray config"                   write_xray_config|| return 1
    run_step "Configuring Nginx WebSocket proxy"     write_nginx_conf "_" || return 1
    run_step "Configuring firewall (UFW)"            setup_firewall   || return 1
    if ! run_step "Installing 'menu' shortcut + cron" install_shortcut; then
        warn "Shortcut not installed (check SCRIPT_URL). You can still run this script directly."
    fi
    touch "$FLAG_FILE"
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

draw_header() {
    clear
    local os exp ram up dom
    os="$(lsb_release -ds 2>/dev/null)"; [[ -z "$os" ]] && os="$(. /etc/os-release; echo "$PRETTY_NAME")"
    exp="$(chage -l root 2>/dev/null | awk -F': ' '/Account expires/{print $2}')"; [[ -z "$exp" ]] && exp="Unknown"
    ram="$(free -m | awk '/^Mem:/{printf "%s MB / %s MB", $3, $2}')"
    up="$(uptime -p | sed 's/^up //')"
    dom="$(get_domain)"; [[ -z "$dom" ]] && dom="Not Set"

    echo -e "${C}╔══════════════════════════════════════════════════════════╗${N}"
    echo -e "${C}║${M}                      ★  EYAD TECH  ★                     ${C}║${N}"
    echo -e "${C}║${W}                 VPN Management Script                    ${C}║${N}"
    echo -e "${C}╠══════════════════════════════════════════════════════════╣${N}"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "OS"       "$os"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "Expiry"   "$exp"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "RAM"      "$ram"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "Uptime"   "$up"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "IP"       "$(get_ip)"
    printf "${C}║${N} ${Y}%-11s${N}: ${G}%-44s${N} ${C}║${N}\n" "Domain"   "$dom"
    echo -e "${C}╠══════════════════════════════════════════════════════════╣${N}"
    printf "${C}║${N} ${W}SSH${N}:${G}%-4s${N} ${W}VLESS${N}:${G}%-4s${N} ${W}VMess${N}:${G}%-4s${N} ${W}Trojan${N}:${G}%-4s${N} ${W}SS${N}:${G}%-4s${N}    ${C}║${N}\n" \
        "$(count_ssh)" "$(count_xray vless-ws)" "$(count_xray vmess-ws)" "$(count_xray trojan-ws)" "$(count_xray ss-ws)"
    echo -e "${C}╚══════════════════════════════════════════════════════════╝${N}"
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
        echo -e "${Y}TLS  (443):${N}"
        echo -e "${G}$(make_link "$proto" "$id" "$name" tls)${N}"
        echo
    else
        warn "No SSL yet - TLS link not available. Use 'Domain Setup' to enable it."
    fi
    echo -e "${Y}Non-TLS (80):${N}"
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
    sed -i "/^${proto}|${name}|/d" "$DB_FILE" 2>/dev/null
}

xray_create() {   # proto label
    local proto="$1" label="$2" tag="${1}-ws" name days exp id email client
    draw_header; echo -e "\n${W}  Create $label user${N}\n"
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
    draw_header; echo -e "\n${W}  Delete $label user${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username to delete : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    xray_user_exists "$tag" "${name}@${proto}" || { err "User not found."; pause; return; }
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
    draw_header; echo -e "\n${W}  $2 users${N}\n"
    xray_list_inline "$1"; pause
}

xray_show() {
    local proto="$1" tag="${1}-ws" name id
    draw_header; echo -e "\n${W}  Show $2 link${N}\n"
    xray_list_inline "$proto"
    read -rp "  Username : " name
    valid_name "$name" || { err "Invalid name."; pause; return; }
    id="$(xray_get_secret "$tag" "${name}@${proto}")"
    [[ -z "$id" ]] && { err "User not found."; pause; return; }
    echo -e "  ${Y}Secret :${N} $id"
    print_links "$proto" "$id" "$name"
    pause
}

xray_menu() {   # proto label
    local proto="$1" label="$2" c
    while true; do
        draw_header
        echo -e "\n${W}  $label Manager${N}\n"
        echo -e "  ${G}1)${N} Create user"
        echo -e "  ${G}2)${N} Delete user"
        echo -e "  ${G}3)${N} List users"
        echo -e "  ${G}4)${N} Show user link"
        echo -e "  ${R}0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) xray_create "$proto" "$label" ;;
            2) xray_delete "$proto" "$label" ;;
            3) xray_list   "$proto" "$label" ;;
            4) xray_show   "$proto" "$label" ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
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
ssh_create() {
    local u p days exp port
    draw_header; echo -e "\n${W}  Create SSH user${N}\n"
    read -rp "  Username : " u
    valid_name "$u" || { err "Invalid name (3-32 chars: letters, numbers, _ -)"; pause; return; }
    id "$u" &>/dev/null && { err "User already exists on the system."; pause; return; }
    read -rsp "  Password (empty = random) : " p; echo
    [[ -z "$p" ]] && p="$(cat /proc/sys/kernel/random/uuid | tr -d '-' | cut -c1-12)"
    read -rp "  Days valid [30] : " days; days="${days:-30}"
    [[ "$days" =~ ^[0-9]+$ ]] || { err "Days must be a number."; pause; return; }
    exp="$(date -d "+${days} days" +%F)"

    useradd -M -s /bin/false "$u" || { err "useradd failed."; pause; return; }
    echo "${u}:${p}" | chpasswd
    chage -E "$exp" "$u"

    port="$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config)"; port="${port:-22}"
    echo; ok "SSH user created"
    echo -e "  ${Y}Host     :${N} $(get_host)"
    echo -e "  ${Y}Port     :${N} $port"
    echo -e "  ${Y}Username :${N} $u"
    echo -e "  ${Y}Password :${N} $p"
    echo -e "  ${Y}Expires  :${N} $exp"
    pause
}

ssh_delete() {
    local u uid
    draw_header; echo -e "\n${W}  Delete SSH user${N}\n"
    ssh_list_inline
    read -rp "  Username to delete : " u
    valid_name "$u" || { err "Invalid name."; pause; return; }
    uid="$(id -u "$u" 2>/dev/null)"
    if [[ -z "$uid" || "$uid" -lt 1000 || "$u" == "nobody" ]]; then
        err "User not found (or protected)."; pause; return
    fi
    pkill -KILL -u "$u" 2>/dev/null
    userdel -f "$u" && ok "User '$u' deleted." || err "userdel failed."
    pause
}

ssh_list_inline() {
    local u exp n=0
    echo -e "  ${W}#   Username                 Expires${N}"
    while IFS=: read -r u _ uid _; do
        [[ "$uid" -ge 1000 && "$u" != "nobody" ]] || continue
        exp="$(chage -l "$u" 2>/dev/null | awk -F': ' '/Account expires/{print $2}')"
        n=$((n+1)); printf "  ${G}%-3s %-24s %s${N}\n" "$n" "$u" "${exp:--}"
    done < /etc/passwd
    [[ $n -eq 0 ]] && echo -e "  ${Y}(no users)${N}"
    echo
}

ssh_menu() {
    local c
    while true; do
        draw_header
        echo -e "\n${W}  SSH Manager${N}\n"
        echo -e "  ${G}1)${N} Create user"
        echo -e "  ${G}2)${N} Delete user"
        echo -e "  ${G}3)${N} List users"
        echo -e "  ${R}0)${N} Back"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) ssh_create ;;
            2) ssh_delete ;;
            3) draw_header; echo -e "\n${W}  SSH users${N}\n"; ssh_list_inline; pause ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  DOMAIN + SSL
# ============================================================================
domain_setup() {
    local d ip resolved email prev
    local -a mail_opt
    draw_header; echo -e "\n${W}  Domain Setup (Nginx + Let's Encrypt)${N}\n"
    read -rp "  Domain (e.g. vpn.example.com) : " d
    d="${d,,}"; d="${d// /}"
    if ! [[ "$d" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
        err "Invalid domain format."; pause; return
    fi

    ip="$(get_ip)"
    resolved="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')"
    if ! grep -qx "$ip" <<< "$resolved"; then
        err "Domain does NOT point to this server."
        echo -e "  ${Y}Server IP     :${N} $ip"
        echo -e "  ${Y}Domain resolves to:${N} ${resolved:-nothing (no A record)}"
        warn "Update your DNS A record to $ip (if using Cloudflare, set it to 'DNS only'), wait for propagation, then retry."
        pause; return
    fi
    ok "DNS check passed ($d -> $ip)"

    read -rp "  Email for SSL notices (optional) : " email
    mail_opt=(--register-unsafely-without-email); [[ -n "$email" ]] && mail_opt=(-m "$email")

    prev="$(get_domain)"
    info "Updating Nginx and requesting certificate..."
    if write_nginx_conf "$d" >>"$LOG_FILE" 2>&1 &&
       certbot --nginx -d "$d" --non-interactive --agree-tos --no-redirect "${mail_opt[@]}"; then
        echo "$d" > "$DOMAIN_FILE"
        systemctl reload nginx
        echo; ok "SSL installed for $d  (auto-renew is handled by certbot)"
    else
        err "Certificate request failed. Check that port 80 is reachable."
        if [[ -n "$prev" && -f "/etc/letsencrypt/live/$prev/fullchain.pem" ]]; then
            write_nginx_conf "$prev" >>"$LOG_FILE" 2>&1
            certbot install --nginx --cert-name "$prev" --non-interactive >>"$LOG_FILE" 2>&1
            warn "Restored previous domain: $prev"
        fi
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
        echo
        echo -e "  ${G}1)${N} SSH Manager"
        echo -e "  ${G}2)${N} VMess Manager"
        echo -e "  ${G}3)${N} VLESS Manager"
        echo -e "  ${G}4)${N} Trojan Manager"
        echo -e "  ${G}5)${N} Shadowsocks Manager"
        echo -e "  ${G}6)${N} Domain Setup (SSL)"
        echo -e "  ${R}0)${N} Exit"
        echo
        read -rp "  Select: " c
        case "$c" in
            1) ssh_menu ;;
            2) xray_menu vmess  "VMess" ;;
            3) xray_menu vless  "VLESS" ;;
            4) xray_menu trojan "Trojan" ;;
            5) xray_menu ss     "Shadowsocks" ;;
            6) domain_setup ;;
            0) clear; exit 0 ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

main() {
    check_root
    if [[ "$1" == "--cleanup" ]]; then cleanup_expired; exit 0; fi
    check_os
    mkdir -p "$APP_DIR"; touch "$DB_FILE"
    if [[ ! -f "$FLAG_FILE" ]]; then
        full_install || { err "Installation failed. Check $LOG_FILE"; exit 1; }
    fi
    main_menu
}

main "$@"
