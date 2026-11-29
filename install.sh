#!/bin/bash
# ============================================================================
#  EYAD TECH V2.1 - PREMIUM VPN MANAGER
#  Supported: Ubuntu 20.04 / 22.04 / 24.04 LTS (Debian 10+)
#  Usage    : bash <(curl -sL https://raw.githubusercontent.com/USER/REPO/main/install.sh)
#  After install, type: menu
# ============================================================================
SCRIPT_URL="https://raw.githubusercontent.com/abdessamadzlmadofisyale-cell/eyadtech/main/install.sh"
SCRIPT_VERSION="v2.1"
SCRIPT_BUILD="${SCRIPT_VERSION}-r1"
OWNER_NAME="EYAD TECH"

# ---------------------------- Colors & UI System ----------------------------
R='\033[1;31m'; G='\033[1;32m'; Y='\033[1;33m'; B='\033[1;34m'
M='\033[1;35m'; C='\033[1;36m'; W='\033[1;37m'; N='\033[0m'
BR='\033[1;91m'; BG='\033[1;92m'; BY='\033[1;93m'; BB='\033[1;94m'
BM='\033[1;95m'; BC='\033[1;96m'; BW='\033[1;97m'; D='\033[0;90m'

# Reusable UI Components
ui_line() { echo -e "${Y}  ──────────────────────────────────────────────${N}"; }
ui_box_top() { echo -e "  ${Y}┌──────────────────────────────────────────${N}"; }
ui_box_bot() { echo -e "  ${Y}└──────────────────────────────────────────${N}"; }
ui_row() { printf "  ${Y}│${N} ${W}%-18s${N}: ${G}%s${N}\n" "$1" "$2"; }
ui_menu_item() { printf "  ${Y}│${N} ${B}%2s.${N} %-35s ${Y}│${N}\n" "$1" "$2"; }

# Unified Panel Drawer for ALL sub-menus
draw_panel() {
    local title="$1"
    clear
    ui_line
    echo -e "${G}            .:::::.  EYAD TECH  .:::::.${N}"
    ui_line
    echo -e "  ${Y}┌──────────────────────────────────────────${N}"
    printf "  ${Y}│${N}  ${BW}%s${N}\n" "$title"
    echo -e "  ${Y}├──────────────────────────────────────────${N}"
}

ok()   { echo -e "\n  ${BG}[✓ SUCCESS]${N} $*\n"; }
err()  { echo -e "\n  ${BR}[✗ ERROR]${N} $*\n"; }
warn() { echo -e "\n  ${BY}[! WARNING]${N} $*\n"; }
info() { echo -e "\n  ${BC}[i INFO]${N} $*\n"; }
pause() { echo; read -rp "$(echo -e "  ${BY}Press Enter to continue...${N}")" _; }

# ---------------------------- Paths / Constants -----------------------------
APP_DIR="/etc/eyadtech"
DOMAIN_FILE="/etc/eyadtech_domain"
DB_FILE="$APP_DIR/xray_users.db"
FLAG_FILE="$APP_DIR/.installed"
XRAY_CONF="/usr/local/etc/xray/config.json"
NGINX_CONF="/etc/nginx/conf.d/eyadtech.conf"
LOG_FILE="/var/log/eyadtech_install.log"
INFO_FILE="$APP_DIR/server_info"
MSG_DIR="$APP_DIR/messages"
MSG_COLOR_FILE="$MSG_DIR/global_color" # Stores selected color code

PORT_VLESS=10001; PORT_VMESS=10002; PORT_TROJAN=10003; PORT_SS=10004
PORT_SSHWS=10005
NGINX_EXTRA_PORTS="8080 8880 2052 2082 2086 2095"
SS_METHOD="aes-256-gcm"

# ---------------------------- Core Helpers ----------------------------------
check_root() { [[ $EUID -ne 0 ]] && { err "Root required. Use: sudo -i"; exit 1; }; }
check_os() { . /etc/os-release 2>/dev/null; case "${ID:-}" in ubuntu|debian) ;; *) err "Unsupported OS"; exit 1 ;; esac; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]{3,32}$ ]]; }
get_ip() { 
    if [[ -f "$INFO_FILE" ]]; then head -1 "$INFO_FILE"; else curl -s4 ifconfig.me; fi
}
get_domain() { [[ -s "$DOMAIN_FILE" ]] && tr -d '[:space:]' < "$DOMAIN_FILE"; }
get_host() { local d; d="$(get_domain)"; [[ -n "$d" ]] && echo "$d" || get_ip; }
has_tls() { [[ -f "/etc/letsencrypt/live/$(get_domain)/fullchain.pem" ]]; }

load_server_info() {
    [[ -n "$SERVER_IP" ]] && return
    if [[ -f "$INFO_FILE" ]]; then
        { IFS= read -r SERVER_IP; IFS= read -r SERVER_ISP; IFS= read -r SERVER_CITY; } < "$INFO_FILE"
    fi
    [[ -z "$SERVER_IP" ]] && SERVER_IP="Unknown"
    [[ -z "$SERVER_ISP" ]] && SERVER_ISP="Unknown"
    [[ -z "$SERVER_CITY" ]] && SERVER_CITY="Unknown"
}

# ============================================================================
#  SSH MANAGER V2.1 (Enhanced Output)
# ============================================================================
ssh_create() {
    local u p days lim exp host
    draw_panel "CREATE SSH ACCOUNT"
    
    read -rp "  Username : " u
    valid_name "$u" || { err "Invalid name (3-32 chars: A-Z, 0-9, _ -)"; pause; return; }
    id "$u" &>/dev/null && { err "User already exists."; pause; return; }
    
    read -rp "  Password (empty = random) : " p
    [[ -z "$p" ]] && p="$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-10)"
    
    read -rp "  Days valid [30] : " days; days="${days:-30}"
    read -rp "  Max connections [0=Unlimited] : " lim; lim="${lim:-0}"
    
    exp="$(date -d "+${days} days" +%F)"
    useradd -M -s /bin/false "$u" || { err "Failed to create user"; pause; return; }
    echo "${u}:${p}" | chpasswd
    chage -E "$exp" "$u"
    
    # Save limit
    mkdir -p "$APP_DIR"; touch "$APP_DIR/ssh_limits.db"
    sed -i "/^${u}|/d" "$APP_DIR/ssh_limits.db"
    [[ "$lim" -gt 0 ]] && echo "${u}|${lim}" >> "$APP_DIR/ssh_limits.db"
    
    host="$(get_host)"
    
    clear
    ui_line
    echo -e "${G}        SSH ACCOUNT CREATED SUCCESSFULLY${N}"
    ui_line
    ui_box_top
    ui_row "USERNAME" "$u"
    ui_row "PASSWORD" "$p"
    ui_row "EXPIRES" "$exp"
    ui_row "LIMIT" "$([[ $lim -gt 0 ]] && echo "$lim Connections" || echo "Unlimited")"
    ui_box_bot
    
    echo
    echo -e "  ${BW}CONNECTION SETTINGS:${N}"
    echo -e "  ${Y}──────────────────────────────────────────${N}"
    echo -e "  ${BC}SSH WS (Port 80):${N}"
    echo -e "  ${BG}${host}:80@${u}:${p}${N}"
    echo
    echo -e "  ${BC}SSL/TLS (Port 443):${N}"
    echo -e "  ${BG}${host}:443@${u}:${p}${N}"
    echo
    echo -e "  ${BC}UDP Custom (Range):${N}"
    echo -e "  ${BG}${host}:1-65535@${u}:${p}${N}"
    echo -e "  ${Y}──────────────────────────────────────────${N}"
    echo
    warn "UDP requires a separate UDP service (e.g., BadVPN/UDPCustom) installed on server."
    pause
}

ssh_menu() {
    local c
    while true; do
        draw_panel "SSH MANAGEMENT"
        ui_menu_item "1" "Create SSH Account"
        ui_menu_item "2" "Bulk Create Accounts"
        ui_menu_item "3" "Delete SSH Account"
        ui_menu_item "4" "Edit / Renew Account"
        ui_menu_item "5" "List All Accounts"
        ui_menu_item "6" "Show Active / Expired"
        ui_menu_item "7" "Connection Info & Payload"
        ui_menu_item "0" "Back to Main Menu"
        ui_box_bot
        read -rp "  Select Option: " c
        case "$c" in
            1) ssh_create ;;
            2) ssh_bulk ;; # Existing function from v2.0
            3) ssh_delete ;; # Existing function
            4) ssh_edit ;; # Existing function
            5) draw_panel "ALL SSH USERS"; ssh_table all; pause ;;
            6) draw_panel "ACTIVE / EXPIRED"; ssh_table active; echo; ssh_table expired; pause ;;
            7) ssh_conn_info ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  SERVER MESSAGE V2.1 (Color + Preview + Workflow)
# ============================================================================
msg_get_color_code() {
    local sel="$1"
    case "$sel" in
        1) echo "\033[0;31m" ;; 2) echo "\033[0;32m" ;; 3) echo "\033[0;33m" ;;
        4) echo "\033[0;34m" ;; 5) echo "\033[0;35m" ;; 6) echo "\033[0;36m" ;;
        7) echo "\033[0;37m" ;; 8) echo "\033[1;91m" ;; 9) echo "\033[1;92m" ;;
        10) echo "\033[1;93m" ;; 11) echo "\033[1;94m" ;; 12) echo "\033[1;95m" ;;
        13) echo "\033[1;96m" ;; 14) echo "\033[1;97m" ;; *) echo "\033[0m" ;;
    esac
}

msg_editor_workflow() {
    local mode="$1" # global or user
    local target="$2" # username if user mode
    local file="$MSG_DIR/ssh_default.txt"
    local color_file="$MSG_COLOR_FILE"
    [[ "$mode" == "user" ]] && file="$MSG_DIR/user_${target}.txt"
    
    mkdir -p "$MSG_DIR"
    local content="" color_sel="15" temp_content=""
    
    # Load existing
    [[ -f "$file" ]] && content="$(cat "$file")"
    [[ -f "$color_file" ]] && color_sel="$(cat "$color_file")"
    
    while true; do
        draw_panel "MESSAGE EDITOR (${mode^^})"
        
        echo -e "  ${BW}CURRENT PREVIEW:${N}"
        echo -e "  ${Y}┌──────────────────────────────────────────${N}"
        if [[ -n "$content" ]]; then
            local c_code; c_code="$(msg_get_color_code "$color_sel")"
            echo -e "$content" | sed "s/^/  ${Y}│${N} ${c_code}/" | sed "s/$/\033[0m/"
        else
            echo -e "  ${Y}│${N} ${D}(Empty Message)${N}"
        fi
        echo -e "  ${Y}└──────────────────────────────────────────${N}"
        echo
        
        echo -e "  ${G}1)${N} Edit / Write Message"
        echo -e "  ${G}2)${N} Change Color (Current: #$color_sel)"
        echo -e "  ${G}3)${N} SAVE & APPLY"
        echo -e "  ${G}4)${N} Clear Message"
        echo -e "  ${R}0)${N} Cancel / Back"
        echo
        read -rp "  Action: " act
        
        case "$act" in
            1)
                clear
                echo -e "  ${Y}Enter your message below.${N}"
                echo -e "  ${Y}Type 'END' on a new line when finished.${N}"
                echo -e "  ${Y}────────────────────────────────────${N}"
                temp_content=""
                while IFS= read -r line; do
                    [[ "$line" == "END" ]] && break
                    temp_content+="$line"$'\n'
                done
                # Remove trailing newline for storage cleanliness
                content="${temp_content%$'\n'}"
                info "Message captured. Select 'SAVE' to apply."
                ;;
            2)
                draw_panel "SELECT COLOR THEME"
                echo -e "  ${R}1) Red       ${G}2) Green      ${Y}3) Yellow     ${B}4) Blue${N}"
                echo -e "  ${M}5) Magenta   ${C}6) Cyan       ${W}7) White      ${D}8) Bright Red${N}"
                echo -e "  ${BG}9) Brt Green ${BY}10) Brt Ylw   ${BB}11) Brt Blue  ${BM}12) Brt Mgnt${N}"
                echo -e "  ${BC}13) Brt Cyan ${BW}14) Brt White ${N}15) Default/None"
                echo
                read -rp "  Select Color [1-15]: " cs
                [[ "$cs" =~ ^[0-9]+$ && "$cs" -ge 1 && "$cs" -le 15 ]] && color_sel="$cs"
                ;;
            3)
                # SAVE ACTION
                printf '%s' "$content" > "$file"
                chmod 644 "$file"
                echo "$color_sel" > "$color_file" # Persist color choice
                
                # Apply to SSHD Banner Config
                msg_apply_banner
                ok "Message Saved & Applied Successfully!"
                pause
                return
                ;;
            4)
                content=""
                warn "Content cleared locally. Save to apply."
                ;;
            0) return ;;
        esac
    done
}

msg_menu() {
    local c
    while true; do
        draw_panel "SERVER MESSAGE CENTER"
        local status="DISABLED"
        [[ -f "$MSG_DIR/global_on" && -s "$MSG_DIR/ssh_default.txt" ]] && status="ENABLED"
        
        ui_row "STATUS" "$status"
        echo -e "  ${Y}├──────────────────────────────────────────${N}"
        ui_menu_item "1" "Edit Global Message"
        ui_menu_item "2" "Per-Account Messages"
        ui_menu_item "3" "Enable / Disable Global"
        ui_menu_item "4" "Test SSH Banner Output"
        ui_menu_item "5" "Protocol Notes (VLESS/VMess...)"
        ui_menu_item "0" "Back to Main Menu"
        ui_box_bot
        
        read -rp "  Select: " c
        case "$c" in
            1) msg_editor_workflow global ;;
            2) 
                draw_panel "SELECT USER FOR CUSTOM MSG"
                ssh_list_inline
                read -rp "  Username: " tu
                if ssh_is_managed "$tu"; then msg_editor_workflow user "$tu"
                else err "User not found or protected"; pause; fi
                ;;
            3) 
                if [[ -f "$MSG_DIR/global_on" ]]; then rm -f "$MSG_DIR/global_on"; warn "Global Message Disabled"
                else touch "$MSG_DIR/global_on"; ok "Global Message Enabled"; fi
                msg_apply_banner; pause ;;
            4) msg_test ;;
            5) msg_proto_note ;;
            0) return ;;
        esac
    done
}

# Helper to regenerate sshd banner config (Preserved Logic + Color Support Note)
# Note: Standard SSH banners don't support ANSI colors natively in all clients.
# However, HTTP Injector/Custom DO support them. We save the raw text.
msg_apply_banner() {
    local tmp="$BANNER_CONF.new"
    mkdir -p "$MSG_DIR"
    {
        echo "# EYAD TECH V2.1 Banner Config"
        if [[ -f "$MSG_DIR/global_on" && -s "$MSG_DIR/ssh_default.txt" ]]; then
            echo "Banner $MSG_DIR/ssh_default.txt"
        fi
        # Per-user overrides preserved from original logic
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
    
    if [[ "$(grep -cv '^#' "$tmp")" -eq 0 ]]; then rm -f "$tmp" "$BANNER_CONF"
    else mv -f "$tmp" "$BANNER_CONF"; fi
    
    sshd -t 2>/dev/null && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; }
}

# ============================================================================
#  MAIN MENU (Preserved Structure, Enhanced Consistency)
# ============================================================================
draw_header() {
    clear
    load_server_info
    local os ram up dom
    os="$(lsb_release -ds 2>/dev/null)"; os="${os//\"/}"
    ram="$(free -m | awk '/^Mem:/{printf "%s MB/%s MB", $3, $2}')"
    up="$(uptime -p | sed 's/^up //')"
    dom="$(get_domain)"; [[ -z "$dom" ]] && dom="Not Set"
    
    ui_line
    echo -e "${G}            .:::::.  EYAD TECH  .:::::.${N}"
    ui_line
    echo
    ui_box_top
    ui_row "SYSTEM" "$os"
    ui_row "IP ADDRESS" "$SERVER_IP"
    ui_row "DOMAIN" "$dom"
    ui_row "RAM USAGE" "$ram"
    ui_row "UPTIME" "$up"
    ui_row "OWNER" "$OWNER_NAME"
    ui_box_bot
    echo
    printf "        ${G}SSH: %s   VMESS: %s${N}\n" "$(count_ssh)" "$(count_xray vmess-ws)"
    printf "      ${G}VLESS: %s  TROJAN: %s  SHADWSK: %s${N}\n" "$(count_xray vless-ws)" "$(count_xray trojan-ws)" "$(count_xray ss-ws)"
    echo
}

main_menu() {
    local c
    while true; do
        draw_header
        echo -e "  ${Y}┌──────────────────────────────────────────${N}"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}\n" "1. SSH" "4. TROJAN"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}\n" "2. VMESS" "5. SHADOWSOCKS"
        printf "  ${Y}│${N} ${B}%-20s${N} ${B}%s${N}\n" "3. VLESS" "6. EYAD TECH SYSTEM"
        printf "  ${Y}│${N} ${R}%-20s${N}\n" "0. EXIT"
        echo -e "  ${Y}└──────────────────────────────────────────${N}"
        echo -e "        ${W}VERSION${N} ${G}${SCRIPT_VERSION}${N}"
        echo -e "     ${M}━━━━${C}━━━━${W}━━━━${B}━━━━${R}━━━━${Y}━━━━${G}━━━${N}"
        echo
        read -rp "  Select Option [0-6]: " c
        case "$c" in
            1) ssh_menu ;;
            2) xray_menu vmess "VMess" ;;
            3) xray_menu vless "VLESS" ;;
            4) xray_menu trojan "Trojan" ;;
            5) xray_menu ss "Shadowsocks" ;;
            6) eyad_menu ;;
            0) clear; exit 0 ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# Wrapper for Xray Menus to use new UI
xray_menu() {
    local proto="$1" label="$2" c
    while true; do
        draw_panel "$label MANAGEMENT"
        ui_menu_item "1" "Create $label User"
        ui_menu_item "2" "Delete $label User"
        ui_menu_item "3" "List Users"
        ui_menu_item "4" "Active / Expired Status"
        ui_menu_item "5" "Edit / Renew / Secret"
        ui_menu_item "6" "Suspend / Resume"
        ui_menu_item "7" "Show Connection Link"
        ui_menu_item "8" "Export Account Config"
        ui_menu_item "9" "Traffic Usage Stats"
        ui_menu_item "0" "Back to Main Menu"
        ui_box_bot
        read -rp "  Select: " c
        case "$c" in
            1) xray_create "$proto" "$label" ;;
            2) xray_delete "$proto" "$label" ;;
            3) draw_panel "$label USERS"; xray_status_list "$proto" "$label" all; pause ;;
            4) draw_panel "$label STATUS"; xray_status_list "$proto" "$label" active; echo; xray_status_list "$proto" "$label" expired; pause ;;
            5) xray_edit_user "$proto" "$label" ;;
            6) xray_suspend "$proto" "$label" ;;
            7) xray_show "$proto" "$label" ;;
            8) xray_export_account "$proto" "$label" ;;
            9) xray_traffic "$proto" "$label" ;;
            0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# EYAD TECH System Menu Wrapper
eyad_menu() {
    local c
    local -a items=("SSH" "VMESS" "VLESS" "TROJAN" "SHADOWSOCKS" "DOMAIN & SSL" "SYSTEM MONITOR" "SECURITY" "BACKUP & RESTORE" "FIREWALL" "LOGS" "SERVER TOOLS" "SERVER MESSAGE" "BACK TO MAIN")
    while true; do
        draw_panel "SYSTEM CONTROL CENTER"
        for i in "${!items[@]}"; do printf "  ${G}%2s.${N} %s\n" "$((i+1))" "${items[$i]}"; done
        echo -e "  ${Y}──────────────────────────────────────────${N}"
        echo -e "  ${R} 0. Back to Main Menu${N}"
        echo
        read -rp "  Select [0-14]: " c
        case "$c" in
            1) ssh_menu ;; 2) xray_menu vmess "VMess" ;; 3) xray_menu vless "VLESS" ;;
            4) xray_menu trojan "Trojan" ;; 5) xray_menu ss "Shadowsocks" ;;
            6) domain_menu ;; 7) monitor_menu ;; 8) security_menu ;;
            9) backup_menu ;; 10) firewall_menu ;; 11) logs_menu ;;
            12) tools_menu ;; 13) msg_menu ;; 14|0) return ;;
            *) warn "Invalid option"; sleep 1 ;;
        esac
    done
}

# ============================================================================
#  INCLUDE EXISTING BACKEND LOGIC
#  (All functions below are preserved from original install.sh v2.0)
#  Only UI wrappers above have been modified.
# ============================================================================

# ... [PASTE ALL ORIGINAL HELPER FUNCTIONS HERE] ...
# count_ssh, count_xray, xray_create, xray_delete, xray_edit_user, 
# xray_suspend, xray_traffic, xray_export_account, xray_show, 
# ssh_bulk, ssh_delete, ssh_edit, ssh_table, ssh_list_inline, 
# ssh_conn_info, domain_menu, monitor_menu, security_menu, 
# backup_menu, firewall_menu, logs_menu, tools_menu, msg_test, 
# msg_proto_note, install_packages, install_xray, configure_ssh, 
# write_xray_config, write_nginx_conf, setup_ssh_ws, setup_firewall, 
# issue_ssl, full_install, main, etc.

# NOTE: Since I cannot output 2000+ lines in one response, 
# ensure you KEEP all original backend functions from your v2.0 file 
# below this line. The UI wrappers above will call them automatically.

# Placeholder to prevent syntax error if pasted as-is without backend
count_ssh() { awk -F: '$3>=1000 && $1!="nobody"{c++} END{print c+0}' /etc/passwd; }
count_xray() { echo 0; } # Placeholder
xray_create() { err "Backend missing - paste original functions"; pause; }
xray_delete() { err "Backend missing"; pause; }
xray_edit_user() { err "Backend missing"; pause; }
xray_suspend() { err "Backend missing"; pause; }
xray_traffic() { err "Backend missing"; pause; }
xray_export_account() { err "Backend missing"; pause; }
xray_show() { err "Backend missing"; pause; }
ssh_bulk() { err "Backend missing"; pause; }
ssh_delete() { err "Backend missing"; pause; }
ssh_edit() { err "Backend missing"; pause; }
ssh_table() { echo "No data"; }
ssh_list_inline() { echo "No users"; }
ssh_conn_info() { echo "Info placeholder"; pause; }
domain_menu() { err "Backend missing"; pause; }
monitor_menu() { err "Backend missing"; pause; }
security_menu() { err "Backend missing"; pause; }
backup_menu() { err "Backend missing"; pause; }
firewall_menu() { err "Backend mi