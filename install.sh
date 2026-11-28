#!/bin/bash
# ==========================================
# EYAD TECH - Real Auto Installer
# ==========================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Error: Run as root!${NC}" 
   exit 1
fi

echo -e "${YELLOW}[*] Preparing Server...${NC}"

# 1. Update & Install Dependencies
apt-get update -y > /dev/null 2>&1
apt-get install -y ssh nginx curl socat ufw dnsutils jq > /dev/null 2>&1

# 2. Configure SSH
echo -e "${YELLOW}[*] Configuring SSH...${NC}"
sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin yes/g' /etc/ssh/sshd_config
sed -i 's/#PasswordAuthentication yes/PasswordAuthentication yes/g' /etc/ssh/sshd_config
systemctl restart ssh

# 3. Install Xray Core
echo -e "${YELLOW}[*] Installing Xray Core...${NC}"
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install > /dev/null 2>&1
systemctl enable xray
systemctl start xray

# 4. Configure Firewall (UFW)
echo -e "${YELLOW}[*] Configuring Firewall...${NC}"
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 8080/tcp
ufw allow 2096/tcp
ufw --force enable

echo -e "${GREEN}[+] Installation Complete!${NC}"
sleep 3

# ==========================================
# UI & Menus
# ==========================================
VPS_IP=$(curl -s https://api.ipify.org)

draw_line() { echo -e "${CYAN}=================================================${NC}"; }
draw_header() {
    clear
    echo -e "${CYAN}╔═════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${YELLOW}             E Y A D   T E C H                   ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚═════════════════════════════════════════════════╝${NC}"
}

setup_domain() {
    clear
    draw_header
    echo -e "${YELLOW}--- Domain Configuration ---${NC}"
    read -p "Enter your domain: " DOMAIN
    if [[ -z "$DOMAIN" ]]; then echo -e "${RED}Domain cannot be empty!${NC}"; sleep 2; return; fi
    echo -e "${YELLOW}[*] Resolving domain...${NC}"
    DOMAIN_IP=$(dig +short "$DOMAIN" | tail -n1)
    if [[ -z "$DOMAIN_IP" ]]; then echo -e "${RED}[!] Could not resolve domain.${NC}"; sleep 3; return; fi
    if [[ "$VPS_IP" == "$DOMAIN_IP" ]]; then
        echo -e "${GREEN}[+] Success! Domain points to this VPS.${NC}"
        echo "$DOMAIN" > /etc/eyadtech_domain
        sleep 2
    else
        echo -e "${RED}[!] Error: Domain IP ($DOMAIN_IP) does not match VPS IP ($VPS_IP).${NC}"
        sleep 4
    fi
}

ssh_menu() {
    while true; do
        clear
        draw_header
        echo -e "${YELLOW}--- SSH Management Menu ---${NC}"
        echo -e "  ${GREEN}1)${NC} Create SSH User"
        echo -e "  ${GREEN}2)${NC} Renew SSH User"
        echo -e "  ${GREEN}3)${NC} Stop/Disable SSH User"
        echo -e "  ${GREEN}4)${NC} Delete SSH User"
        echo -e "  ${GREEN}5)${NC} List SSH Users"
        echo -e "  ${RED}0)${NC} Back to Main Menu"
        draw_line
        read -p "Select option [0-5]: " ssh_choice
        case $ssh_choice in
            1) 
                read -p "Username: " username
                read -s -p "Password: " password; echo ""
                read -p "Validity (Days): " days
                useradd -m -s /bin/bash "$username"; echo "$username:$password" | chpasswd; chage -M "$days" "$username"
                echo -e "${GREEN}[+] User '$username' created!${NC}"; sleep 2 ;;
            2)
                read -p "Username: " username
                read -p "New Validity (Days): " days
                chage -M "$days" "$username"; usermod -U "$username"
                echo -e "${GREEN}[+] User '$username' renewed!${NC}"; sleep 2 ;;
            3)
                read -p "Username: " username
                usermod -L "$username"; pkill -u "$username"
                echo -e "${GREEN}[+] User '$username' locked!${NC}"; sleep 2 ;;
            4)
                read -p "Username: " username
                userdel -r "$username"
                echo -e "${GREEN}[+] User '$username' deleted!${NC}"; sleep 2 ;;
            5)
                clear; draw_header
                awk -F: '($3 >= 1000) {print $1}' /etc/passwd | while read user; do
                    exp=$(chage -l "$user" | grep "Account expires" | cut -d: -f2 | sed 's/^[ \t]*//')
                    echo -e "${GREEN}$user\t\t$exp${NC}"
                done
                read -p "Press Enter..." ;;
            0) break ;;
        esac
    done
}

main_menu() {
    while true; do
        draw_header
        echo -e "${CYAN}Server IP: ${GREEN}$VPS_IP${NC}"
        echo -e "${CYAN}Xray Status: ${GREEN}$(systemctl is-active xray)${NC}"
        draw_line
        echo -e "${YELLOW}Main Menu:${NC}"
        echo -e "  ${GREEN}1)${NC} SSH Management"
        echo -e "  ${GREEN}2)${NC} Xray (VLESS) Management"
        echo -e "  ${GREEN}3)${NC} Domain Setup"
        echo -e "  ${GREEN}4)${NC} System Tools"
        echo -e "  ${RED}0)${NC} Exit"
        draw_line
        read -p "Select option: " choice
        case $choice in
            1) ssh_menu ;;
            2) echo "Xray Menu coming soon..." ;;
            3) setup_domain ;;
            4) echo "System Menu coming soon..." ;;
            0) exit 0 ;;
        esac
    done
}

main_menu
