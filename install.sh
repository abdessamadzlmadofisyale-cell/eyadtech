#!/bin/bash
# ==========================================
# EYAD TECH - Premium Script (Real Version)
# ==========================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# --- 1. Install Dependencies ---
install_deps() {
    apt-get update -y > /dev/null 2>&1
    apt-get install -y nginx curl jq socat certbot python3-certbot-nginx dnsutils > /dev/null 2>&1
    # Install Xray
    bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install > /dev/null 2>&1
}

# --- 2. Setup Domain & SSL ---
setup_domain() {
    clear
    echo -e "${YELLOW}--- Domain Setup ---${NC}"
    read -p "Enter your domain (e.g., vpn.eyadtech.com): " DOMAIN
    if [[ -z "$DOMAIN" ]]; then return; fi
    
    echo "$DOMAIN" > /etc/eyadtech_domain
    echo -e "${YELLOW}[*] Requesting SSL Certificate...${NC}"
    
    # Assuming Nginx is running, get SSL
    certbot --nginx -d $DOMAIN --non-interactive --agree-tos -m admin@$DOMAIN > /dev/null 2>&1
    echo -e "${GREEN}[+] Domain setup complete!${NC}"
    sleep 2
}

# --- 3. Main Menu (Hamza Tech Style) ---
show_menu() {
    clear
    SYS_OS=$(lsb_release -ds 2>/dev/null || echo "Ubuntu")
    EXP=$(chage -l root | grep "Account expires" | cut -d: -f2 | sed 's/^[ \t]*//')
    RAM=$(free -m | awk '/Mem:/ { print $3" MB / "$2" MB" }')
    UP=$(uptime -p | sed 's/up //')
    IP=$(curl -s ifconfig.me)
    DOMAIN=$(cat /etc/eyadtech_domain 2>/dev/null || echo "Not Set")
    
    echo -e "${CYAN}=================================================${NC}"
    echo -e "                ${YELLOW}E Y A D   T E C H${NC}"
    echo -e "${CYAN}=================================================${NC}"
    echo -e " ${RED}SYS OS${NC} : $SYS_OS"
    echo -e " ${RED}Expiration${NC} : $EXP"
    echo -e " ${RED}RAM${NC} : $RAM"
    echo -e " ${RED}UP${NC} : $UP"
    echo -e " ${RED}IP${NC} : $IP"
    echo -e " ${RED}DOMAIN${NC} : $DOMAIN"
    echo -e "${CYAN}=================================================${NC}"
    
    # Count users
    SSH_COUNT=$(awk -F: '($3 >= 1000) {print $1}' /etc/passwd | wc -l)
    VLESS_COUNT=$(jq '.inbounds[0].settings.clients | length' /usr/local/etc/xray/config.json 2>/dev/null || echo "0")
    
    echo -e " SSH: $SSH_COUNT   VLESS: $VLESS_COUNT   TROJAN: 0"
    echo -e "${CYAN}=================================================${NC}"
    echo -e " ${GREEN}1.${NC} SSH Manager        ${GREEN}4.${NC} Trojan Manager"
    echo -e " ${GREEN}2.${NC} VMess Manager      ${GREEN}5.${NC} Shadowsocks"
    echo -e " ${GREEN}3.${NC} VLESS Manager      ${GREEN}6.${NC} Domain Setup"
    echo -e " ${RED}0.${NC} Exit"
    echo -e "${CYAN}=================================================${NC}"
    echo -e " ${YELLOW}LATEST VERSION${NC}"
    read -p "Select From Options [ 0 - 6 ] : " choice
    
    case $choice in
        1) ssh_menu ;;
        3) vless_menu ;;
        6) setup_domain ;;
        0) exit 0 ;;
        *) show_menu ;;
    esac
}

# --- 4. VLESS Manager (Real Logic) ---
vless_menu() {
    clear
    if [ ! -f /etc/eyadtech_domain ]; then
        echo -e "${RED}[!] Please setup your domain first (Option 6).${NC}"
        sleep 3
        return
    fi
    DOMAIN=$(cat /etc/eyadtech_domain)
    
    echo -e "${YELLOW}--- VLESS Manager ---${NC}"
    echo -e "1) Create User"
    echo -e "2) List Users"
    echo -e "0) Back"
    read -p "Select: " v_choice
    
    if [ "$v_choice" == "1" ]; then
        read -p "Username: " user
        UUID=$(cat /proc/sys/kernel/random/uuid)
        
        # Add to config
        jq --arg uuid "$UUID" --arg email "$user" '.inbounds[0].settings.clients += [{"id": $uuid, "email": $email}]' /usr/local/etc/xray/config.json > /tmp/xray.json
        mv /tmp/xray.json /usr/local/etc/xray/config.json
        systemctl restart xray
        
        echo -e "${GREEN}[+] User $user created!${NC}"
        echo -e "${CYAN}Your VLESS Link:${NC}"
        echo -e "vless://$UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&type=ws&host=$DOMAIN&path=%2Feyad#EYAD-$user"
        read -p "Press Enter..."
    fi
}

# --- 5. SSH Manager ---
ssh_menu() {
    clear
    echo -e "${YELLOW}--- SSH Manager ---${NC}"
    read -p "Username: " user
    read -s -p "Password: " pass; echo ""
    read -p "Days: " days
    useradd -m -s /bin/bash "$user"
    echo "$user:$pass" | chpasswd
    chage -M "$days" "$user"
    echo -e "${GREEN}[+] SSH User created!${NC}"
    sleep 2
}

# --- Main Execution ---
install_deps
# Setup basic Xray config if not exists
if [ ! -f /usr/local/etc/xray/config.json ]; then
    echo '{"inbounds":[{"port":10000,"protocol":"vless","settings":{"clients":[],"decryption":"none"},"streamSettings":{"network":"ws","wsSettings":{"path":"/eyad"}}}],"outbounds":[{"protocol":"freedom"}]}' > /usr/local/etc/xray/config.json
fi

show_menu
