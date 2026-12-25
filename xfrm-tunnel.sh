#!/usr/bin/env bash

set -e

# Terminal Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
NC='\033[0m'

# Check Root Access
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}[!] Please run as root (sudo -i).${NC}"
    exit 1
fi

SCRIPT_DIR="/etc/xfrm-tunnels"
mkdir -p "$SCRIPT_DIR"

# Detect Public IP
get_public_ip() {
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}'
}

# Optimize Linux Network Kernel for GRE + XFRM
optimize_kernel() {
    echo -e "${YELLOW}[+] Optimizing system network parameters...${NC}"
    modprobe ip_gre 2>/dev/null || true
    modprobe xfrm_interface 2>/dev/null || true
    cat <<EOF > /etc/sysctl.d/99-xfrm-tunnel.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.ip_forward=1
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
net.core.rmem_max=67108864
net.core.wmem_max=67108864
EOF
    sysctl --system >/dev/null 2>&1 || true
}

# Install Dependencies
install_dependencies() {
    echo -e "${YELLOW}[+] Checking dependencies...${NC}"
    if ! command -v openssl &>/dev/null || ! command -v ip &>/dev/null || ! command -v curl &>/dev/null; then
        apt-get update -y >/dev/null 2>&1
        apt-get install -y curl iproute2 openssl iputils-ping cron >/dev/null 2>&1
    fi
    systemctl enable cron >/dev/null 2>&1 || true
    systemctl start cron >/dev/null 2>&1 || true
    optimize_kernel
}

# Generate 36-byte (72 hex chars) key for rfc4106(gcm(aes))
generate_random_key() {
    openssl rand -hex 36
}

# Create Tunnel Up/Down Scripts & Systemd Service
create_tunnel_service() {
    local ROLE="$1"       # outside | iran
    local TUN_ID="$2"
    local LOCAL_IP="$3"
    local REMOTE_IP="$4"
    local CIPHER_KEY="$5"
    local MTU_SIZE="$6"

    local GRE_DEV="gre-tun${TUN_ID}"
    local XFRM_DEV="xfrm-tun${TUN_ID}"
    local GRE_KEY=$((1000 + TUN_ID))
    local REQ_ID=$((1000 + TUN_ID))
    local IF_ID=$(printf "0x%08x" $((0x11220000 + TUN_ID)))
    local SPI_OUT_TO_IR=$(printf "0x%04x" $((0x1000 + TUN_ID * 2 - 1)))
    local SPI_IR_TO_OUT=$(printf "0x%04x" $((0x1000 + TUN_ID * 2)))

    local GRE_IR="10.99.${TUN_ID}.1"
    local GRE_OUT="10.99.${TUN_ID}.2"
    local XFRM_IR="10.100.${TUN_ID}.1"
    local XFRM_OUT="10.100.${TUN_ID}.2"

    local GRE_LOCAL GRE_REMOTE XFRM_LOCAL XFRM_REMOTE SPI_OUT SPI_IN
    if [ "$ROLE" == "outside" ]; then
        GRE_LOCAL="$GRE_OUT"
        GRE_REMOTE="$GRE_IR"
        XFRM_LOCAL="$XFRM_OUT"
        XFRM_REMOTE="$XFRM_IR"
        SPI_OUT="$SPI_OUT_TO_IR"
        SPI_IN="$SPI_IR_TO_OUT"
    else
        GRE_LOCAL="$GRE_IR"
        GRE_REMOTE="$GRE_OUT"
        XFRM_LOCAL="$XFRM_IR"
        XFRM_REMOTE="$XFRM_OUT"
        SPI_OUT="$SPI_IR_TO_OUT"
        SPI_IN="$SPI_OUT_TO_IR"
    fi

    local SERVICE_NAME="xfrm-${ROLE}-${TUN_ID}"
    local RUNNER="${SCRIPT_DIR}/${SERVICE_NAME}.sh"

    cat <<EOF > "$RUNNER"
#!/usr/bin/env bash
# ROLE=${ROLE}
# TUN_ID=${TUN_ID}
# REMOTE_IP=${REMOTE_IP}
# XFRM_LOCAL=${XFRM_LOCAL}
# XFRM_REMOTE=${XFRM_REMOTE}
# MTU=${MTU_SIZE}

ACTION="\$1"
MTU="${MTU_SIZE}"
GRE_MTU=\$((MTU + 72))

down_tunnel() {
    ip xfrm policy delete src 0.0.0.0/0 dst 0.0.0.0/0 dir out if_id ${IF_ID} 2>/dev/null || true
    ip xfrm policy delete src 0.0.0.0/0 dst 0.0.0.0/0 dir in if_id ${IF_ID} 2>/dev/null || true
    ip xfrm policy delete src 0.0.0.0/0 dst 0.0.0.0/0 dir fwd if_id ${IF_ID} 2>/dev/null || true
    ip xfrm state delete src ${GRE_LOCAL} dst ${GRE_REMOTE} proto esp spi ${SPI_OUT} 2>/dev/null || true
    ip xfrm state delete src ${GRE_REMOTE} dst ${GRE_LOCAL} proto esp spi ${SPI_IN} 2>/dev/null || true
    ip link del ${XFRM_DEV} 2>/dev/null || true
    ip link del ${GRE_DEV} 2>/dev/null || true
}

up_tunnel() {
    down_tunnel
    modprobe ip_gre 2>/dev/null || true
    modprobe xfrm_interface 2>/dev/null || true

    ip tunnel add ${GRE_DEV} mode gre local ${LOCAL_IP} remote ${REMOTE_IP} ttl 255 key ${GRE_KEY}
    ip addr add ${GRE_LOCAL}/30 dev ${GRE_DEV}
    ip link set ${GRE_DEV} mtu \${GRE_MTU} up

    ip link add ${XFRM_DEV} type xfrm dev ${GRE_DEV} if_id ${IF_ID}
    ip addr add ${XFRM_LOCAL}/30 dev ${XFRM_DEV}
    ip link set ${XFRM_DEV} mtu \${MTU} up

    ip xfrm state add src ${GRE_LOCAL} dst ${GRE_REMOTE} proto esp spi ${SPI_OUT} reqid ${REQ_ID} mode tunnel aead 'rfc4106(gcm(aes))' 0x${CIPHER_KEY} 128 if_id ${IF_ID}
    ip xfrm state add src ${GRE_REMOTE} dst ${GRE_LOCAL} proto esp spi ${SPI_IN} reqid ${REQ_ID} mode tunnel aead 'rfc4106(gcm(aes))' 0x${CIPHER_KEY} 128 if_id ${IF_ID}

    ip xfrm policy add src 0.0.0.0/0 dst 0.0.0.0/0 dir out tmpl src ${GRE_LOCAL} dst ${GRE_REMOTE} proto esp spi ${SPI_OUT} reqid ${REQ_ID} mode tunnel if_id ${IF_ID}
    ip xfrm policy add src 0.0.0.0/0 dst 0.0.0.0/0 dir in tmpl src ${GRE_REMOTE} dst ${GRE_LOCAL} proto esp spi ${SPI_IN} reqid ${REQ_ID} mode tunnel if_id ${IF_ID}
    ip xfrm policy add src 0.0.0.0/0 dst 0.0.0.0/0 dir fwd tmpl src ${GRE_REMOTE} dst ${GRE_LOCAL} proto esp spi ${SPI_IN} reqid ${REQ_ID} mode tunnel if_id ${IF_ID}
}

case "\$ACTION" in
    up) up_tunnel ;;
    down) down_tunnel ;;
    *) echo "Usage: \$0 {up|down}"; exit 1 ;;
esac
EOF
    chmod +x "$RUNNER"

    cat <<EOF > /etc/systemd/system/${SERVICE_NAME}.service
[Unit]
Description=GRE+XFRM Tunnel (${ROLE}) - ID ${TUN_ID}
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${RUNNER} up
ExecStop=${RUNNER} down

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1
    systemctl restart "${SERVICE_NAME}"
}

# 1. Setup Outside Node (Server)
setup_outside() {
    install_dependencies
    echo -e "\n${CYAN}==================================================${NC}"
    echo -e "${GREEN}      Setup Outside Node (GRE + XFRM Server)      ${NC}"
    echo -e "${CYAN}==================================================${NC}"
    echo -e "${YELLOW}Notice: Run this step on the Outside server FIRST.${NC}\n"

    read -p "Tunnel ID (1-250, unique per Iran server) [Default: 1]: " TUN_ID
    TUN_ID=${TUN_ID:-1}

    MY_IP=$(get_public_ip)
    read -p "Outside Server Public IP [Default: ${MY_IP}]: " LOCAL_IP
    LOCAL_IP=${LOCAL_IP:-$MY_IP}

    read -p "Iran Server Public IP: " REMOTE_IP
    while [ -z "$REMOTE_IP" ]; do
        echo -e "${RED}[!] Iran IP cannot be empty.${NC}"
        read -p "Iran Server Public IP: " REMOTE_IP
    done

    read -p "XFRM MTU Size [Default: 1400]: " MTU_SIZE
    MTU_SIZE=${MTU_SIZE:-1400}

    SUGGESTED_KEY=$(generate_random_key)
    echo -e "Suggested Key: ${GREEN}$SUGGESTED_KEY${NC}"
    read -p "Security Key (Press Enter to use suggested): " CIPHER_KEY
    CIPHER_KEY=${CIPHER_KEY:-$SUGGESTED_KEY}

    create_tunnel_service "outside" "$TUN_ID" "$LOCAL_IP" "$REMOTE_IP" "$CIPHER_KEY" "$MTU_SIZE"

    echo -e "\n${GREEN}[✓] Outside Node configured and running.${NC}"
    echo -e "--------------------------------------------------"
    echo -e "Tunnel ID       : ${CYAN}${TUN_ID}${NC}"
    echo -e "Outside IP      : ${CYAN}${LOCAL_IP}${NC}"
    echo -e "Iran IP         : ${CYAN}${REMOTE_IP}${NC}"
    echo -e "Local XFRM IP   : ${GREEN}10.100.${TUN_ID}.2${NC} (Use this in Xray/Forward)"
    echo -e "Remote XFRM IP  : ${CYAN}10.100.${TUN_ID}.1${NC}"
    echo -e "MTU             : ${CYAN}${MTU_SIZE}${NC}"
    echo -e "Security Key    : ${YELLOW}${CIPHER_KEY}${NC}"
    echo -e "--------------------------------------------------"
    read -p "Press Enter to return to main menu..." DUMMY
}

# 2. Setup Iran Node (Client)
setup_iran() {
    install_dependencies
    echo -e "\n${CYAN}==================================================${NC}"
    echo -e "${GREEN}        Setup Iran Node (GRE + XFRM Client)       ${NC}"
    echo -e "${CYAN}==================================================${NC}"
    echo -e "${YELLOW}Notice: Run this step on the Iran server SECOND.${NC}\n"

    read -p "Tunnel ID (Must match Outside) [Default: 1]: " TUN_ID
    TUN_ID=${TUN_ID:-1}

    MY_IP=$(get_public_ip)
    read -p "Iran Server Public IP [Default: ${MY_IP}]: " LOCAL_IP
    LOCAL_IP=${LOCAL_IP:-$MY_IP}

    read -p "Outside Server Public IP: " REMOTE_IP
    while [ -z "$REMOTE_IP" ]; do
        echo -e "${RED}[!] Outside IP cannot be empty.${NC}"
        read -p "Outside Server Public IP: " REMOTE_IP
    done

    read -p "XFRM MTU Size (Must match Outside) [Default: 1400]: " MTU_SIZE
    MTU_SIZE=${MTU_SIZE:-1400}

    read -p "Security Key (Must match Outside): " CIPHER_KEY
    while [ -z "$CIPHER_KEY" ]; do
        echo -e "${RED}[!] Key cannot be empty.${NC}"
        read -p "Security Key: " CIPHER_KEY
    done

    create_tunnel_service "iran" "$TUN_ID" "$LOCAL_IP" "$REMOTE_IP" "$CIPHER_KEY" "$MTU_SIZE"

    echo -e "\n${GREEN}[✓] Iran Node configured and active.${NC}"
    echo -e "--------------------------------------------------"
    echo -e "Tunnel ID       : ${CYAN}${TUN_ID}${NC}"
    echo -e "Local XFRM IP   : ${CYAN}10.100.${TUN_ID}.1${NC}"
    echo -e "Outside XFRM IP : ${GREEN}10.100.${TUN_ID}.2${NC} (Forward traffic here)"
    echo -e "--------------------------------------------------"
    echo -e "${YELLOW}[*] Testing encrypted tunnel ping (5 packets)...${NC}"
    if ping -c 5 -W 1 "10.100.${TUN_ID}.2"; then
        echo -e "${GREEN}[✓] Tunnel is UP and passing traffic!${NC}"
    else
        echo -e "${RED}[!] Ping failed. Check Outside setup, Key, or Tunnel ID.${NC}"
    fi
    read -p "Press Enter to return to main menu..." DUMMY
}

# 3. Network Diagnostics and Auto-MTU Sweeper
test_network() {
    echo -e "\n${CYAN}==================================================${NC}"
    echo -e "${GREEN}         Network & Auto-MTU Diagnostics           ${NC}"
    echo -e "${CYAN}==================================================${NC}"

    read -p "Remote Server IP (Public or Tunnel 10.100.x.x): " DEST_IP
    if [ -z "$DEST_IP" ]; then
        echo -e "${RED}[!] IP cannot be empty.${NC}"
        return
    fi

    echo -e "\n${YELLOW}[1] Ping & Packet Loss Check (25 packets)...${NC}"
    ping -c 25 -W 1 "$DEST_IP" || echo -e "${RED}[!] ICMP ping dropped.${NC}"

    echo -e "\n${YELLOW}[2] MTU Sweeper (Checking fragmentation threshold)...${NC}"
    MTU_TESTS=(1472 1420 1400 1380 1350 1300)
    BEST_MTU=1400

    for MTU in "${MTU_TESTS[@]}"; do
        PACKET_SIZE=$((MTU - 28))
        echo -ne "Testing MTU ${MTU} (Payload: ${PACKET_SIZE})... "
        if ping -M do -s "$PACKET_SIZE" -c 2 -W 2 "$DEST_IP" >/dev/null 2>&1; then
            echo -e "${GREEN}Passed (No Fragmentation)${NC}"
            BEST_MTU=$MTU
            break
        else
            echo -e "${RED}Fragmented / Dropped${NC}"
        fi
    done

    echo -e "\n--------------------------------------------------"
    echo -e "Recommended XFRM MTU: ${GREEN}${BEST_MTU}${NC}"
    echo -e "--------------------------------------------------"
    read -p "Press Enter to return..." DUMMY
}

# 4. Auto-Restart Scheduled Watchdog
setup_timer() {
    echo -e "\n${CYAN}==================================================${NC}"
    echo -e "${GREEN}            Auto-Restart Tunnel Timer             ${NC}"
    echo -e "${CYAN}==================================================${NC}"
    echo "1. Restart tunnels every 1 Hour"
    echo "2. Restart tunnels every 3 Hours"
    echo "3. Restart tunnels every 6 Hours"
    echo "4. Custom interval (in hours)"
    echo "5. Disable and Remove Auto-Restart Timer"
    echo "0. Back to Main Menu"
    echo "--------------------------------------------------"
    read -p "Select option [0-5]: " TIMER_CHOICE

    CRON_FILE="/etc/cron.d/xfrm-autorestart"

    case $TIMER_CHOICE in
        1)
            echo "0 * * * * root systemctl restart 'xfrm-*' >/dev/null 2>&1" > "$CRON_FILE"
            chmod 644 "$CRON_FILE"
            echo -e "${GREEN}[✓] Auto-restart set to EVERY 1 HOUR.${NC}"
            ;;
        2)
            echo "0 */3 * * * root systemctl restart 'xfrm-*' >/dev/null 2>&1" > "$CRON_FILE"
            chmod 644 "$CRON_FILE"
            echo -e "${GREEN}[✓] Auto-restart set to EVERY 3 HOURS.${NC}"
            ;;
        3)
            echo "0 */6 * * * root systemctl restart 'xfrm-*' >/dev/null 2>&1" > "$CRON_FILE"
            chmod 644 "$CRON_FILE"
            echo -e "${GREEN}[✓] Auto-restart set to EVERY 6 HOURS.${NC}"
            ;;
        4)
            read -p "Enter interval in hours (1-23): " CUSTOM_H
            if [[ "$CUSTOM_H" =~ ^[0-9]+$ ]] && [ "$CUSTOM_H" -ge 1 ] && [ "$CUSTOM_H" -le 23 ]; then
                echo "0 */${CUSTOM_H} * * * root systemctl restart 'xfrm-*' >/dev/null 2>&1" > "$CRON_FILE"
                chmod 644 "$CRON_FILE"
                echo -e "${GREEN}[✓] Auto-restart set to EVERY ${CUSTOM_H} HOURS.${NC}"
            else
                echo -e "${RED}[!] Invalid hour value.${NC}"
            fi
            ;;
        5)
            rm -f "$CRON_FILE"
            echo -e "${YELLOW}[✓] Auto-restart timer disabled and removed.${NC}"
            ;;
        *) return ;;
    esac
    read -p "Press Enter to return..." DUMMY
}

# 5, 6, 7. Unified Interactive Tunnel Selector
tunnel_selector_action() {
    local ACTION_MODE="$1"
    clear
    echo -e "${CYAN}==================================================================${NC}"
    echo -e "${GREEN}                    INSTALLED XFRM TUNNELS                        ${NC}"
    echo -e "${CYAN}==================================================================${NC}"

    mapfile -t SVC_FILES < <(ls /etc/systemd/system/xfrm-*.service 2>/dev/null || true)

    if [ ${#SVC_FILES[@]} -eq 0 ]; then
        echo -e "${YELLOW}No active GRE+XFRM tunnels found on this server.${NC}"
        read -p "Press Enter to return..." DUMMY
        return
    fi

    local INDEX=1
    declare -A SVC_MAP

    for FILE in "${SVC_FILES[@]}"; do
        SVC_NAME=$(basename "$FILE" .service)
        SVC_MAP[$INDEX]="$SVC_NAME"
        RUNNER="${SCRIPT_DIR}/${SVC_NAME}.sh"

        if systemctl is-active --quiet "$SVC_NAME"; then
            STATUS_STR="${GREEN}ACTIVE${NC}"
        else
            STATUS_STR="${RED}INACTIVE${NC}"
        fi

        REMOTE_IP=$(grep "^# REMOTE_IP=" "$RUNNER" 2>/dev/null | cut -d '=' -f 2 || echo "Unknown")
        XFRM_LOCAL=$(grep "^# XFRM_LOCAL=" "$RUNNER" 2>/dev/null | cut -d '=' -f 2 || echo "Unknown")
        XFRM_REMOTE=$(grep "^# XFRM_REMOTE=" "$RUNNER" 2>/dev/null | cut -d '=' -f 2 || echo "Unknown")
        MTU_VAL=$(grep "^# MTU=" "$RUNNER" 2>/dev/null | cut -d '=' -f 2 || echo "1400")

        if [[ "$SVC_NAME" == *"outside"* ]]; then
            ROLE="${MAGENTA}[Outside]${NC}"
        else
            ROLE="${BLUE}[Iran]${NC}"
        fi

        echo -e "${YELLOW}[${INDEX}]${NC} Service: ${GREEN}${SVC_NAME}${NC} [${STATUS_STR}]"
        echo -e "    Role: ${ROLE} | Peer: ${CYAN}${REMOTE_IP}${NC} | Tunnel: ${CYAN}${XFRM_LOCAL} <-> ${XFRM_REMOTE}${NC} | MTU: ${CYAN}${MTU_VAL}${NC}"
        echo -e "${CYAN}------------------------------------------------------------------${NC}"
        ((INDEX++))
    done

    echo -e "${YELLOW}[0]${NC} Back to Main Menu"
    echo -e "${CYAN}==================================================================${NC}"
    read -p "Select tunnel index [0-$((INDEX-1))]: " SELECTED_NUM

    if [ "$SELECTED_NUM" == "0" ] || [ -z "$SELECTED_NUM" ]; then
        return
    fi

    CHOSEN_SVC="${SVC_MAP[$SELECTED_NUM]}"
    if [ -z "$CHOSEN_SVC" ]; then
        echo -e "${RED}[!] Invalid selection.${NC}"
        sleep 2
        return
    fi

    RUNNER="${SCRIPT_DIR}/${CHOSEN_SVC}.sh"

    if [ "$ACTION_MODE" == "delete" ]; then
        echo -e "\n${RED}You are about to delete: ${YELLOW}${CHOSEN_SVC}${NC}"
        read -p "Confirm deletion? (y/n) [Default: n]: " CONFIRM_DEL
        if [[ "$CONFIRM_DEL" =~ ^[Yy]$ ]]; then
            systemctl stop "$CHOSEN_SVC" 2>/dev/null || true
            systemctl disable "$CHOSEN_SVC" 2>/dev/null || true
            [ -f "$RUNNER" ] && "$RUNNER" down 2>/dev/null || true
            rm -f "/etc/systemd/system/${CHOSEN_SVC}.service" "$RUNNER"
            systemctl daemon-reload
            echo -e "${GREEN}[✓] Tunnel ${CHOSEN_SVC} deleted successfully.${NC}"
        else
            echo -e "${YELLOW}[*] Operation canceled.${NC}"
        fi
        read -p "Press Enter to return..." DUMMY

    elif [ "$ACTION_MODE" == "edit" ]; then
        echo -e "\n${CYAN}--- Edit Tunnel: ${GREEN}${CHOSEN_SVC}${CYAN} ---${NC}"
        echo "1. Change MTU Value"
        echo "2. Manual edit script with Nano"
        echo "3. Restart Tunnel"
        echo "0. Back"
        read -p "Select action [0-3]: " EDIT_OPT

        case $EDIT_OPT in
            1)
                read -p "Enter new XFRM MTU [e.g. 1380]: " NEW_MTU
                if [ -n "$NEW_MTU" ]; then
                    sed -i -E "s/^# MTU=[0-9]+/# MTU=${NEW_MTU}/g" "$RUNNER"
                    sed -i -E "s/^MTU=\"[0-9]+\"/MTU=\"${NEW_MTU}\"/g" "$RUNNER"
                    systemctl restart "$CHOSEN_SVC"
                    echo -e "${GREEN}[✓] MTU updated to ${NEW_MTU} and tunnel restarted.${NC}"
                fi
                read -p "Press Enter to return..." DUMMY
                ;;
            2)
                nano "$RUNNER"
                systemctl restart "$CHOSEN_SVC"
                echo -e "${GREEN}[✓] Tunnel script reloaded and restarted.${NC}"
                read -p "Press Enter to return..." DUMMY
                ;;
            3)
                systemctl restart "$CHOSEN_SVC"
                echo -e "${GREEN}[✓] Tunnel restarted.${NC}"
                sleep 2
                ;;
            *) return ;;
        esac

    elif [ "$ACTION_MODE" == "manage" ]; then
        XFRM_REMOTE=$(grep "^# XFRM_REMOTE=" "$RUNNER" 2>/dev/null | cut -d '=' -f 2 || echo "")
        echo -e "\n${CYAN}--- Manage Tunnel: ${GREEN}${CHOSEN_SVC}${CYAN} ---${NC}"
        echo "1. Ping Remote Tunnel IP (${XFRM_REMOTE})"
        echo "2. Show Systemctl Status"
        echo "3. Show Active XFRM States"
        echo "4. Restart Tunnel"
        echo "5. Toggle Start / Stop"
        echo "0. Back"
        read -p "Select action [0-5]: " MNG_CHOICE

        case $MNG_CHOICE in
            1)
                ping -c 10 -W 1 "$XFRM_REMOTE"
                read -p "Press Enter to return..." DUMMY
                ;;
            2)
                systemctl status "$CHOSEN_SVC" --no-pager
                read -p "Press Enter to return..." DUMMY
                ;;
            3)
                ip xfrm state show
                read -p "Press Enter to return..." DUMMY
                ;;
            4)
                systemctl restart "$CHOSEN_SVC"
                echo -e "${GREEN}[✓] Tunnel restarted.${NC}"
                sleep 2
                ;;
            5)
                if systemctl is-active --quiet "$CHOSEN_SVC"; then
                    systemctl stop "$CHOSEN_SVC"
                    echo -e "${YELLOW}[!] Tunnel stopped.${NC}"
                else
                    systemctl start "$CHOSEN_SVC"
                    echo -e "${GREEN}[✓] Tunnel started.${NC}"
                fi
                sleep 2
                ;;
            *) return ;;
        esac
    fi
}

# Main Menu
main_menu() {
    while true; do
        clear
        echo -e "${CYAN}==================================================${NC}"
        echo -e "${GREEN}         GRE + XFRM (IPsec) Tunnel Manager        ${NC}"
        echo -e "${CYAN}==================================================${NC}"
        echo -e "1. ${BLUE}[STEP 1]${NC} Setup Outside Node (Server)"
        echo -e "2. ${BLUE}[STEP 2]${NC} Setup Iran Node (Client)"
        echo -e "3. Network Diagnostics & Auto-MTU Sweeper"
        echo -e "4. Configure Auto-Restart Timer (Watchdog)"
        echo -e "5. ${YELLOW}[EDIT]${NC}   Edit Tunnel Configuration (MTU)"
        echo -e "6. ${RED}[DELETE]${NC} Delete Tunnel by Index Number"
        echo -e "7. ${MAGENTA}[STATUS]${NC} Ping, Status & XFRM States"
        echo -e "8. Exit"
        echo -e "${CYAN}==================================================${NC}"
        read -p "Select an option [1-8]: " MENU_CHOICE

        case $MENU_CHOICE in
            1) setup_outside ;;
            2) setup_iran ;;
            3) test_network ;;
            4) setup_timer ;;
            5) tunnel_selector_action "edit" ;;
            6) tunnel_selector_action "delete" ;;
            7) tunnel_selector_action "manage" ;;
            8) exit 0 ;;
            *)
                echo -e "${RED}[!] Invalid selection.${NC}"
                sleep 1
                ;;
        esac
    done
}

main_menu
