#!/bin/bash

# CCMv2 Root Certificate Update Script
# This script downloads new certificates from exposed endpoints and updates config.toml
# Supports US, EU, and AP regions

set -eo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Configuration
CONFIG_FILE="/etc/jumpgate/config.toml"
BACKUP_DIR="/etc/jumpgate/backup"
LOG_FILE="/var/log/ccmv2_cert_update.log"
TEMP_DIR="/tmp/ccmv2_cert_update"

get_cert_endpoint() {
    local console_domain=$1
    if [[ "$console_domain" =~ ^https?:// ]]; then
        echo "${console_domain}/pki/relay-ca.pem"
    else
        echo "https://${console_domain}/pki/relay-ca.pem"
    fi
}

# OS Detection
get_os_version() {
    if [ -f /etc/os-release ]; then
        echo "$(grep VERSION_ID /etc/os-release | cut -d '"' -f 2 | cut -f1 -d".")"
    elif [ -f /etc/redhat-release ]; then
        echo "$(grep -oE '[0-9]+' /etc/redhat-release | head -1)"
    else
        echo "6"
    fi
}

logit() {
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    echo "[$timestamp] $*" >> "$LOG_FILE"
}

print_status() {
    local color=$1
    local message=$2
    echo -e "${color}${message}${NC}"
    logit "$message"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        print_status "$RED" "This script must be run as root"
        exit 1
    fi
}

check_dependencies() {
    local missing_deps=()

    for cmd in curl openssl awk systemctl; do
        if ! command -v $cmd &> /dev/null; then
            missing_deps+=("$cmd")
        fi
    done

    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        print_status "$RED" "Missing required dependencies: ${missing_deps[*]}"
        exit 1
    fi

    print_status "$GREEN" "All required dependencies are available"
}

check_config_file() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        print_status "$RED" "Config file $CONFIG_FILE not found. Please ensure CCMv2 is properly installed."
        exit 1
    fi
    print_status "$GREEN" "Found config file: $CONFIG_FILE"
}

check_service_running() {
    print_status "$BLUE" "Checking if jumpgate-agent service is running..."

    if [[ $(get_os_version) -ge 7 ]]; then
        if ! systemctl is-active --quiet jumpgate-agent.service; then
            print_status "$RED" "jumpgate-agent service is not running. Please start the service first."
            exit 1
        fi
    else
        if ! service jumpgate-agent status | grep -q "Active: active"; then
            print_status "$RED" "jumpgate-agent service is not running. Please start the service first."
            exit 1
        fi
    fi

    print_status "$GREEN" "jumpgate-agent service is running"
}

# Download certificate from endpoint
download_certificate() {
    local endpoint=$1
    local cert_file=$2

    print_status "$BLUE" "Downloading certificate from: $endpoint"

    mkdir -p "$TEMP_DIR"

    local max_retries=3
    local retry_count=0

    while [[ $retry_count -lt $max_retries ]]; do
        if curl -f -s -S --connect-timeout 10 --max-time 30 -o "$cert_file" "$endpoint"; then
            if [[ -s "$cert_file" ]]; then
                print_status "$GREEN" "Certificate downloaded successfully"
                return 0
            else
                print_status "$YELLOW" "Downloaded certificate is empty, retrying..."
            fi
        else
            print_status "$YELLOW" "Download failed, attempt $((retry_count + 1)) of $max_retries"
        fi

        retry_count=$((retry_count + 1))
        sleep 2
    done

    print_status "$RED" "Failed to download certificate after $max_retries attempts"
    return 1
}

validate_certificate() {
    local cert_file=$1

    if [[ ! -f "$cert_file" ]]; then
        print_status "$RED" "Certificate file not found: $cert_file"
        return 1
    fi

    if openssl x509 -in "$cert_file" -text -noout >/dev/null 2>&1; then
        local expiry_date=$(openssl x509 -in "$cert_file" -noout -enddate | cut -d= -f2)
        print_status "$GREEN" "Certificate format validation passed"
        print_status "$GREEN" "Certificate expires on: $expiry_date"
        return 0
    else
        print_status "$RED" "Invalid certificate format"
        return 1
    fi
}

BACKUP_FILE_PATH=""

backup_config() {
    local timestamp=$(date +%Y%m%d_%H%M%S)
    local backup_file="$BACKUP_DIR/config.toml.backup.$timestamp"

    mkdir -p "$BACKUP_DIR"
    cp "$CONFIG_FILE" "$backup_file"

    BACKUP_FILE_PATH="$backup_file"

    print_status "$GREEN" "Backup created: $backup_file"
}

restart_service() {
    if [[ $(get_os_version) -ge 7 ]]; then
        systemctl restart jumpgate-agent.service
    else
        service jumpgate-agent restart
    fi
}

check_service_active() {
    if [[ $(get_os_version) -ge 7 ]]; then
        systemctl is-active --quiet jumpgate-agent.service
    else
        service jumpgate-agent status | grep -q "Active: active"
    fi
}

get_service_status() {
    if [[ $(get_os_version) -ge 7 ]]; then
        systemctl status jumpgate-agent.service --no-pager
    else
        service jumpgate-agent status
    fi
}

restart_agent() {
    print_status "$YELLOW" "Restarting jumpgate-agent service..."

    restart_service
    sleep 3

    if check_service_active; then
        print_status "$GREEN" "jumpgate-agent service restarted successfully"
        print_status "$BLUE" "Service status:"
        get_service_status | head -8
        return 0
    else
        print_status "$RED" "Failed to restart jumpgate-agent service"
        get_service_status | head -8
        return 1
    fi
}

update_config() {
    local new_cert_file=$1

    print_status "$YELLOW" "Updating config.toml with new certificate..."

    local temp_config="$TEMP_DIR/config.toml.tmp"

    awk -v cert_file="$new_cert_file" '
    BEGIN {
        in_cert_section = 0
        cert_updated = 0
        new_cert = ""
        cert_line_count = 0
        while ((getline line < cert_file) > 0) {
            cert_line_count++
            new_cert = new_cert (cert_line_count == 1 ? "" : "\n") line
        }
        close(cert_file)
        sub(/\n+$/, "", new_cert)
    }
    /^relayServerCertificate = / {
        printf "relayServerCertificate = \"\"\"%s\"\"\"\n", new_cert
        in_cert_section = 1
        cert_updated = 1
        next
    }
    in_cert_section && /\"\"\"$/ {
        in_cert_section = 0
        next
    }
    !in_cert_section {
        print
    }
    END {
        if (!cert_updated) {
            print "ERROR: relayServerCertificate field not found" > "/dev/stderr"
            exit 1
        }
    }' "$CONFIG_FILE" > "$temp_config"

    mv "$temp_config" "$CONFIG_FILE"
    chmod 644 "$CONFIG_FILE"

    print_status "$GREEN" "Config.toml updated successfully"
}

validate_agent_service() {
    print_status "$YELLOW" "Validating jumpgate-agent service..."
    sleep 10

    if ! check_service_active; then
        print_status "$RED" "jumpgate-agent service is not running"
        return 1
    fi

    local error_count=0
    if [[ $(get_os_version) -ge 7 ]]; then
        error_count=$(journalctl -u jumpgate-agent.service --since "1 minute ago" | grep -i error | wc -l)
    else
        error_count=$(tail -20 /var/log/jumpgate/out.log 2>/dev/null | grep -i error | wc -l)
    fi

    if [[ $error_count -gt 0 ]]; then
        print_status "$RED" "Found $error_count errors in service logs"
        return 1
    fi

    print_status "$GREEN" "Service validation passed"
    return 0
}

rollback() {
    local backup_file=$1

    print_status "$YELLOW" "Rolling back to previous configuration..."

    if [[ -f "$backup_file" ]]; then
        cp "$backup_file" "$CONFIG_FILE"
        chmod 644 "$CONFIG_FILE"

        if restart_agent; then
            print_status "$GREEN" "Rollback completed successfully"
        else
            print_status "$RED" "Rollback failed - service could not be restarted"
        fi
    else
        print_status "$RED" "Backup file not found: $backup_file"
    fi
}

list_backups() {
    print_status "$BLUE" "Available backups:"

    if [[ ! -d "$BACKUP_DIR" ]] || [[ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]]; then
        print_status "$YELLOW" "No backups found"
        return 0
    fi

    ls -lh "$BACKUP_DIR"/config.toml.backup.* 2>/dev/null
}

show_help() {
    cat << EOF
CCMv2 Certificate Auto-Update Script
====================================

Usage:
  $0 update <console_domain>          # Update certificate for specified console_domain
  $0 list-backups             # List available backups
  $0 help                     # Show this help


Examples:
  $0 update mow-prod          # Update using console.my-con.cloudera.com endpoint
  $0 list-backups

Prerequisites:
  - Root access required
  - Internet connectivity to CCM endpoints
  - Required tools: curl, openssl, awk, systemctl

Note:
  This script automatically downloads certificates from Cloudera CCM endpoints
  and updates the jumpgate-agent configuration.
  Console domain parameter is mandatory.
EOF
}


cleanup() {
    if [[ -d "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}

main() {
    local command=${1:-}
    local console_domain=${2:-}

    case "$command" in
        "update")
            if [[ -z "$console_domain" ]]; then
                print_status "$RED" "Error: Console domain parameter is required"
                echo ""
                show_help
                exit 1
            fi
            ;;
        "list-backups")
            list_backups
            exit 0
            ;;
        "help"|"-h"|"--help")
            show_help
            exit 0
            ;;
        *)
            show_help
            exit 1
            ;;
    esac

      local cert_file="$TEMP_DIR/new_ccm_certificate.pem"

    trap cleanup EXIT

    print_status "$BLUE" "=========================================="
    print_status "$BLUE" "CCMv2 Certificate Auto-Update Starting"
    print_status "$BLUE" "=========================================="

    check_root
    check_dependencies
    check_service_running
    check_config_file

    # Download certificate
    local endpoint=$(get_cert_endpoint "$console_domain")
    if ! download_certificate "$endpoint" "$cert_file"; then
        print_status "$RED" "Certificate download failed"
        exit 1
    fi

    # Validate certificate
    if ! validate_certificate "$cert_file"; then
        print_status "$RED" "Certificate validation failed"
        exit 1
    fi

    # Create backup
    backup_config

    # Update configuration
    if ! update_config "$cert_file"; then
        print_status "$RED" "Config update failed"
        rollback "$BACKUP_FILE_PATH"
        exit 1
    fi

    # Restart agent
    if ! restart_agent; then
        print_status "$RED" "Failed to restart agent"
        rollback "$BACKUP_FILE_PATH"
        exit 1
    fi

    # Validate service
    if ! validate_agent_service; then
        print_status "$RED" "Service validation failed"
        rollback "$BACKUP_FILE_PATH"
        exit 1
    fi

    # Success
    print_status "$GREEN" "=========================================="
    print_status "$GREEN" "Certificate update completed successfully!"
    print_status "$GREEN" "Region: $region"
    print_status "$GREEN" "Backup: $BACKUP_FILE_PATH"
    print_status "$GREEN" "=========================================="
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
