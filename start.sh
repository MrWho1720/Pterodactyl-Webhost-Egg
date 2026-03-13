#!/bin/ash

# Colors for output
GREEN="\033[0;32m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
RESET="\033[0m"

log_success() { echo -e "${GREEN}[SUCCESS] $1${RESET}"; }
log_warning() { echo -e "${YELLOW}[WARNING] $1${RESET}"; }
log_error() { echo -e "${RED}[ERROR] $1${RESET}"; }
log_info() { echo -e "${CYAN}[INFO] $1${RESET}"; }

echo -e "\n${CYAN}========================================${RESET}"
echo -e "${CYAN}      Web Server Initialization         ${RESET}"
echo -e "${CYAN}========================================${RESET}\n"

# Verify environment
[ -z "${SERVER_MODE}" ] && SERVER_MODE="php"
if [ "${WORDPRESS}" = "1" ] || [ "${WORDPRESS}" = "true" ]; then SERVER_MODE="wordpress"; fi
if [ "${NAMELESSMC}" = "1" ] || [ "${NAMELESSMC}" = "true" ]; then SERVER_MODE="namelessmc"; fi

log_info "Server Mode: ${SERVER_MODE}"

# Clean up temp directory
rm -rf /home/container/tmp/*
log_success "Temporary files cleared."

cd /home/container/webroot || exit 1

# Auto updater
if [ "${AUTO_UPDATE}" = "1" ] || [ "${AUTO_UPDATE}" = "true" ]; then
    if [ -d .git ]; then
        log_info "Auto-update enabled. Synchronizing with repository..."
        git pull || log_warning "Synchronization failed (pull blocked)."
    fi
fi

# SSL Setup via acme.sh
setup_ssl() {
    if [ -n "${SSL_DOMAIN}" ]; then
        log_info "Checking SSL status for ${SSL_DOMAIN}..."
        
        if [ ! -d "/home/container/.acme.sh" ]; then
            log_info "Deploying acme.sh..."
            curl https://get.acme.sh | sh -s email=${SSL_EMAIL:-admin@${SSL_DOMAIN}}
        fi
        
        ACME="/home/container/.acme.sh/acme.sh --home /home/container/.acme.sh"
        
        # Setup DNS API keys if provided
        if [ -n "${SSL_DNS_API}" ]; then
            for pair in ${SSL_DNS_API}; do
                export "${pair}"
            done
        fi
        
        ISSUE_CMD="${ACME} --issue -d ${SSL_DOMAIN}"
        if [ -n "${SSL_DNS}" ]; then
            ISSUE_CMD="${ISSUE_CMD} --dns ${SSL_DNS}"
        else
            ISSUE_CMD="${ISSUE_CMD} --standalone --httpport 80"
        fi
        
        log_info "Verifying certificate validity..."
        if ${ISSUE_CMD} --force; then
            log_success "SSL Certificate is valid."
            SSL_ENABLED=true
            CERT_PATH="/home/container/.acme.sh/${SSL_DOMAIN}_ecc/${SSL_DOMAIN}.cer"
            KEY_PATH="/home/container/.acme.sh/${SSL_DOMAIN}_ecc/${SSL_DOMAIN}.key"
        else
            log_error "SSL validation failed. Using non-SSL fallback."
            SSL_ENABLED=false
        fi
    else
        SSL_ENABLED=false
    fi
}

setup_ssl

# Dependencies / Package Manager
if [ "${SERVER_MODE}" = "node" ] || [ "${SERVER_MODE}" = "bun" ]; then
    if [ -n "${INSTALL_CMD}" ]; then
        log_info "Executing installation command: ${INSTALL_CMD}"
        ${INSTALL_CMD}
    else
        log_info "Auto-scanning for dependencies..."
        if [ -f "bun.lockb" ] && command -v bun >/dev/null; then
            log_info "Bun detected. Installing..."
            bun install
        elif [ -f "package.json" ]; then
            if command -v npm >/dev/null; then
                log_info "NPM detected. Installing..."
                npm install
            elif command -v yarn >/dev/null; then
                 log_info "Yarn detected. Installing..."
                 yarn install
            fi
        fi
    fi
fi

if [ -n "${COMPOSER_MODULES}" ] && command -v composer >/dev/null; then
    log_info "Installing PHP modules: ${COMPOSER_MODULES}"
    composer require ${COMPOSER_MODULES} --working-dir=/home/container/webroot
fi

# PHP-FPM Configuration
setup_php() {
    log_info "Optimizing PHP parameters..."
    if [ -f "/home/container/php-fpm/php.ini" ]; then
        sed -i -e "s/^upload_max_filesize.*/upload_max_filesize = ${PHP_UPLOAD_MB:-100}M/" \
               -e "s/^post_max_size.*/post_max_size = ${PHP_UPLOAD_MB:-100}M/" \
               -e "s/^memory_limit.*/memory_limit = ${PHP_MEM_LIMIT:-256M}/" /home/container/php-fpm/php.ini
    fi

    log_info "Starting PHP process manager..."
    for v in 84 83 82 81 80; do
        if [ -x "/usr/sbin/php-fpm${v}" ]; then
            /usr/sbin/php-fpm${v} --fpm-config /home/container/php-fpm/php-fpm.conf --daemonize && log_success "PHP service started." && return
        fi
    done
    log_error "PHP engine failed to start."
}

start_nginx() {
    CFG="default.conf"
    case "${SERVER_MODE}" in
        "static") CFG="static.conf" ;;
        "node"|"bun") CFG="proxy.conf" ;;
        "nextcloud") CFG="nextcloud.conf" ;;
        "custom") CFG="${CUSTOM_CONF:-nginx/conf.d/custom.conf}" ;;
        *) CFG="default.conf" ;;
    esac

    log_info "Loading engine configuration: ${CFG}"
    
    if [ "${SERVER_MODE}" = "custom" ] && [ -f "/home/container/${CFG}" ]; then
        cp -f "/home/container/${CFG}" /home/container/nginx/conf.d/active_config.conf
    elif [ -f "/home/container/nginx/conf.d/${CFG}" ]; then
        cp -f "/home/container/nginx/conf.d/${CFG}" /home/container/nginx/conf.d/active_config.conf
    else
        log_warning "Configuration file missing. Using system default."
        cp -f /home/container/nginx/conf.d/default.conf /home/container/nginx/conf.d/active_config.conf
    fi

    LSTN="listen ${SERVER_PORT:-8080};"
    if [ "${SSL_ENABLED}" = "true" ]; then
        LSTN="listen ${SERVER_PORT:-8080} ssl;"
        sed -i "/listen {{SERVER_PORT}};/a \    ssl_certificate ${CERT_PATH};\n    ssl_certificate_key ${KEY_PATH};" /home/container/nginx/conf.d/active_config.conf
    fi

    sed -i "s/listen {{SERVER_PORT}};/${LSTN}/g" /home/container/nginx/conf.d/active_config.conf
    sed -i "s/{{SERVER_PORT}}/${SERVER_PORT:-8080}/g" /home/container/nginx/conf.d/active_config.conf
    sed -i "s/{{NODE_PORT}}/${NODE_PORT:-3000}/g" /home/container/nginx/conf.d/active_config.conf
    sed -i "s/{{PHP_UPLOAD_MB}}/${PHP_UPLOAD_MB:-100}/g" /home/container/nginx/conf.d/active_config.conf

    log_info "Starting web server engine..."
    /usr/sbin/nginx -c /home/container/nginx/nginx.conf -p /home/container/
    log_success "Web server engine online."
}

case "${SERVER_MODE}" in
    "php"|"wordpress"|"namelessmc"|"nextcloud")
        setup_php
        start_nginx
        ;;
    "static")
        start_nginx
        ;;
    "node")
        log_info "Starting application: ${NODE_CMD}"
        eval "${NODE_CMD}" &
        start_nginx
        ;;
    "bun")
        log_info "Starting application: ${NODE_CMD}"
        eval "${NODE_CMD}" &
        start_nginx
        ;;
    "custom")
        setup_php
        start_nginx
        ;;
    *)
        log_error "Operation mode invalid: ${SERVER_MODE}"
        exit 1
        ;;
esac

log_success "Initialization complete. Server ready."
exec tail -f /dev/null
