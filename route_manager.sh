#!/bin/bash

# IP Route Manager for Ubuntu
# Manages policy-based routing for specific IPs through different interfaces

# Colors for better UI
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration files
RT_TABLES="/etc/iproute2/rt_tables"
ROUTES_CONFIG="/etc/network/custom_routes.conf"
SETUP_SCRIPT="/usr/local/bin/setup-custom-routes.sh"
SERVICE_FILE="/etc/systemd/system/custom-routes.service"

# Check if running as root
check_root() {
    if [ "$EUID" -ne 0 ]; then 
        echo -e "${RED}Please run as root (use sudo)${NC}"
        exit 1
    fi
}

# Initialize configuration file if it doesn't exist
init_config() {
    # Create directory if it doesn't exist
    mkdir -p "$(dirname "$ROUTES_CONFIG")"
    
    if [ ! -f "$ROUTES_CONFIG" ]; then
        touch "$ROUTES_CONFIG"
        echo "# Custom routes configuration" > "$ROUTES_CONFIG"
        echo "# Format: DESTINATION_IP|INTERFACE|TABLE_NUMBER|PRIORITY" >> "$ROUTES_CONFIG"
    fi
}

# Get list of network interfaces
get_interfaces() {
    ip -o link show | awk -F': ' '{print $2}' | grep -v lo
}

# Show available interfaces with details
show_interfaces() {
    echo -e "\n${BLUE}Available Network Interfaces:${NC}"
    echo "----------------------------------------"
    local i=1
    while IFS= read -r iface; do
        local ip_addr=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
        local status=$(ip link show "$iface" | grep -oP '(?<=state )\w+')
        if [ -n "$ip_addr" ]; then
            echo -e "${GREEN}[$i]${NC} $iface - IP: $ip_addr (Status: $status)"
        else
            echo -e "${YELLOW}[$i]${NC} $iface - No IP assigned (Status: $status)"
        fi
        ((i++))
    done < <(get_interfaces)
    echo "----------------------------------------"
}

# Setup routing table for an interface
setup_routing_table() {
    local iface=$1
    local table_num=$2
    local table_name="${iface}_table"
    
    # Check if table already exists
    if ! grep -q "^$table_num $table_name" "$RT_TABLES"; then
        echo "$table_num $table_name" >> "$RT_TABLES"
        echo -e "${GREEN}Created routing table: $table_name (ID: $table_num)${NC}"
    fi
    
    # Get interface IP and gateway
    local iface_ip=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
    local iface_subnet=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[\d.]+/\d+')
    
    if [ -z "$iface_ip" ]; then
        echo -e "${RED}Warning: Interface $iface has no IP address${NC}"
        return 1
    fi
    
    # Try to find gateway
    local gateway=$(ip route | grep "default.*$iface" | awk '{print $3}')
    
    if [ -z "$gateway" ]; then
        echo -e "${YELLOW}No default gateway found for $iface${NC}"
        read -p "Enter gateway IP for $iface (or press Enter to skip): " gateway
    fi
    
    # Add routes to the table
    ip route flush table "$table_name" 2>/dev/null
    
    if [ -n "$iface_subnet" ]; then
        ip route add "$iface_subnet" dev "$iface" src "$iface_ip" table "$table_name" 2>/dev/null
    fi
    
    if [ -n "$gateway" ]; then
        ip route add default via "$gateway" dev "$iface" table "$table_name" 2>/dev/null
        echo -e "${GREEN}Setup routing table for $iface with gateway $gateway${NC}"
    else
        echo -e "${YELLOW}Setup routing table for $iface without default gateway${NC}"
    fi
}

# Add a new route
add_route() {
    echo -e "\n${BLUE}=== Add New Route ===${NC}\n"
    
    # Get destination IP
    read -p "Enter destination IP or subnet (e.g., 192.168.1.100 or 10.0.0.0/24): " dest_ip
    
    if [ -z "$dest_ip" ]; then
        echo -e "${RED}Destination IP cannot be empty${NC}"
        return
    fi
    
    # Show interfaces
    show_interfaces
    
    # Select interface
    echo ""
    read -p "Enter interface name (e.g., eth2, wlan0): " iface
    
    # Validate interface
    if ! ip link show "$iface" &>/dev/null; then
        echo -e "${RED}Interface $iface does not exist${NC}"
        return
    fi
    
    # Change this line in add_route()
    [ -z "$default_priority" ] || [ "$default_priority" -lt 100 ] && default_priority=1000
    [ -z "$table_num" ] && table_num=200
    
    # Get priority
    local last_priority=$(ip rule list | grep -oP 'pref \K\d+' | sort -n | tail -1)
    local default_priority=$((last_priority + 1))
    [ -z "$default_priority" ] && default_priority=1000
    
    read -p "Enter priority [$default_priority]: " priority
    priority=${priority:-$default_priority}
    
    # Setup routing table
    setup_routing_table "$iface" "$table_num"
    
    # Add the rule
    local table_name="${iface}_table"
    ip rule add to "$dest_ip" table "$table_name" priority "$priority" 2>/dev/null
    
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}✓ Route added successfully!${NC}"
        echo -e "  Destination: $dest_ip → Interface: $iface (Priority: $priority)"
        
        # Save to config
        echo "$dest_ip|$iface|$table_num|$priority" >> "$ROUTES_CONFIG"
        
        # Update persistent script
        create_persistent_script
    else
        echo -e "${RED}Failed to add route. It might already exist.${NC}"
    fi
}

# Show current routes
show_routes() {
    echo -e "\n${BLUE}=== Current Custom Routes ===${NC}\n"
    
    echo -e "${YELLOW}Policy Routing Rules:${NC}"
    ip rule list | grep -v "^0:" | nl -w2 -s'. '
    
    echo -e "\n${YELLOW}Configured Routes (from config file):${NC}"
    if [ -f "$ROUTES_CONFIG" ] && [ -s "$ROUTES_CONFIG" ]; then
        echo "----------------------------------------"
        local i=1
        while IFS='|' read -r dest iface table_num priority; do
            # Skip comments and empty lines
            [[ "$dest" =~ ^#.*$ ]] && continue
            [ -z "$dest" ] && continue
            
            echo -e "${GREEN}[$i]${NC} $dest → $iface (Priority: $priority)"
            ((i++))
        done < "$ROUTES_CONFIG"
        echo "----------------------------------------"
    else
        echo "No custom routes configured yet."
    fi
    
    echo -e "\n${YELLOW}Active Routing Tables:${NC}"
    grep -E "^[0-9]+ [a-z]" "$RT_TABLES" | grep -v "^255\|^254\|^253\|^0"
}

# Delete a route
delete_route() {
    echo -e "\n${BLUE}=== Delete Route ===${NC}\n"
    
    local routes=()
    local sources=()
    local i=1
    
    echo "Select route to delete:"
    echo "----------------------------------------"
    
    # 1. Load from config file
    if [ -f "$ROUTES_CONFIG" ] && [ -s "$ROUTES_CONFIG" ]; then
        while IFS='|' read -r dest iface table_num priority; do
            [[ "$dest" =~ ^#.*$ ]] && continue
            [ -z "$dest" ] && continue
            
            echo -e "${GREEN}[$i]${NC} $dest → $iface (Priority: $priority) ${YELLOW}[saved]${NC}"
            routes+=("$dest|$iface|$table_num|$priority")
            sources+=("config")
            ((i++))
        done < "$ROUTES_CONFIG"
    fi
    
    # 2. Add active orphaned rules
    while read -r line; do
        if [[ "$line" =~ from\ all\ to\ ([0-9.]+(/[0-9]+)?)\ lookup\ ([a-z0-9_]+) ]]; then
            local dest="${BASH_REMATCH[1]}"
            local table="${BASH_REMATCH[3]}"
            local iface="${table%_table}"
            local priority=$(echo "$line" | grep -oP '^\d+' | head -1)
            
            local found=0
            for route in "${routes[@]}"; do
                if [[ "$route" == "$dest|$iface|"* ]]; then
                    found=1
                    break
                fi
            done
            
            if [ $found -eq 0 ]; then
                echo -e "${GREEN}[$i]${NC} $dest → $iface (Priority: $priority) ${RED}[active only]${NC}"
                routes+=("$dest|$iface|unknown|$priority")
                sources+=("active")
                ((i++))
            fi
        fi
    done < <(ip rule list)
    
    [ ${#routes[@]} -eq 0 ] && echo -e "${YELLOW}No routes found.${NC}" && return

    read -p "Enter number to delete (or 'q'): " choice
    [[ "$choice" == "q" ]] && return
    
    local selected="${routes[$((choice-1))]}"
    local source="${sources[$((choice-1))]}"
    IFS='|' read -r dest iface table_num priority <<< "$selected"

    # Attempt deletion from system (ignore failure if rule is already gone)
    ip rule del priority "$priority" to "$dest" 2>/dev/null
    echo -e "${GREEN}✓ Removed from active system (if existed).${NC}"

    # Always remove from config if it was a 'saved' route
    if [ "$source" = "config" ]; then
        local escaped_dest=$(echo "$dest" | sed 's/[\.\/]/\\&/g')
        sed -i "/^$escaped_dest|$iface|$table_num|$priority/d" "$ROUTES_CONFIG"
        echo -e "${GREEN}✓ Removed from config file.${NC}"
        create_persistent_script
    fi
}

# Create persistent script
create_persistent_script() {
    cat > "$SETUP_SCRIPT" << 'SCRIPT_END'
#!/bin/bash
# Auto-generated script to restore custom routes

ROUTES_CONFIG="/etc/network/custom_routes.conf"

# Wait for network to be ready
sleep 2

# Clear old rules (except default ones)
for rule in $(ip rule list | grep -oP '^\d+(?=:)' | grep -v '^0$\|^32766$\|^32767$' | sort -rn); do
    ip rule del pref "$rule" 2>/dev/null
done

# Read and apply routes
if [ -f "$ROUTES_CONFIG" ]; then
    while IFS='|' read -r dest iface table_num priority; do
        [[ "$dest" =~ ^#.*$ ]] && continue
        [ -z "$dest" ] && continue
        
        table_name="${iface}_table"
        
        # Get interface details
        iface_ip=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
        iface_subnet=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[\d.]+/\d+')
        gateway=$(ip route | grep "default.*$iface" | awk '{print $3}')
        
        # Setup routing table
        if [ -n "$iface_ip" ]; then
            ip route flush table "$table_name" 2>/dev/null
            [ -n "$iface_subnet" ] && ip route add "$iface_subnet" dev "$iface" src "$iface_ip" table "$table_name" 2>/dev/null
            [ -n "$gateway" ] && ip route add default via "$gateway" dev "$iface" table "$table_name" 2>/dev/null
            
            # Add rule
            ip rule add to "$dest" table "$table_name" priority "$priority" 2>/dev/null
        fi
    done < "$ROUTES_CONFIG"
fi
SCRIPT_END

    chmod +x "$SETUP_SCRIPT"
    
    # Create systemd service
    cat > "$SERVICE_FILE" << SERVICE_END
[Unit]
Description=Custom Network Routes
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SETUP_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SERVICE_END

    systemctl daemon-reload
    systemctl enable custom-routes.service 2>/dev/null
    
    echo -e "${GREEN}Persistent configuration updated${NC}"
}

# Apply routes from config
apply_routes() {
    echo -e "\n${BLUE}Applying routes from configuration...${NC}\n"
    
    if [ -f "$SETUP_SCRIPT" ]; then
        bash "$SETUP_SCRIPT"
        echo -e "${GREEN}✓ Routes applied${NC}"
    else
        echo -e "${YELLOW}No configuration to apply${NC}"
    fi
}

# Main menu
main_menu() {
    while true; do
        echo -e "\n${BLUE}╔════════════════════════════════════╗${NC}"
        echo -e "${BLUE}║   IP Route Manager for Ubuntu      ║${NC}"
        echo -e "${BLUE}╚════════════════════════════════════╝${NC}\n"
        echo "1) Add new route"
        echo "2) Show current routes"
        echo "3) Delete a route"
        echo "4) Show network interfaces"
        echo "5) Apply/Reload routes"
        echo "6) Exit"
        echo ""
        read -p "Select option [1-6]: " choice
        
        case $choice in
            1) add_route ;;
            2) show_routes ;;
            3) delete_route ;;
            4) show_interfaces ;;
            5) apply_routes ;;
            6) echo -e "${GREEN}Goodbye!${NC}"; exit 0 ;;
            *) echo -e "${RED}Invalid option${NC}" ;;
        esac
        
        echo ""
        read -p "Press Enter to continue..."
    done
}

# Entry point
check_root
init_config
main_menu