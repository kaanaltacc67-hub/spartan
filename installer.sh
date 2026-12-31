#!/usr/bin/env bash

set -euo pipefail
trap 'echo "[ERR] An error occurred at line ${LINENO} while executing: ${BASH_COMMAND}" | tee /dev/tty >&2' ERR

TITLE="Spartan Installer"
SCRIPT_VERSION="1.0.0"
PACKAGE_URL="https://raw.githubusercontent.com/kaanaltacc67-hub/spartan/main/spartan.zip"
LOG="/var/log/spartan_installer.log"
DOMAIN=""
APP_DIR="/var/www/spartan"
APP_DEFAULT_DIR="/var/www/spartan"
IONCUBE_DIR="/usr/local/ioncube"
BACKUP_DIR="/tmp/spartan"
CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
APP_USER_DEFAULT="www-data"
APP_GROUP_DEFAULT="www-data"
PHP_VER="8.4"

ACTION=""
ASSUME_YES=0
SHOW_HELP=0
NONINTERACTIVE=0
USED_APP_DIR=0

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

ts() { date +"%Y-%m-%d %H:%M:%S"; }
hr() { printf -- "---------------------------------------------------------------------\n"; }
section() { hr; echo "[$(ts)] >>> $*"; hr; }
cmdshow() { printf "\n$ %s\n\n" "$*"; }
run(){
    local first="$1"
    local desc cmdstr
    shift
    if have "$first" >/dev/null 2>&1; then
        cmdstr="$first"
        [[ $# -gt 0 ]] && cmdstr="$cmdstr $*"
        desc="Running: $cmdstr"
    else
        desc="$first"
        cmdstr="$*"
    fi
    
    section "$desc"
    cmdshow "$cmdstr"
    "$@"
    return $?
}

need_root(){ [[ $EUID -eq 0 ]] || { echo "Run as root (sudo)."; exit 1; }; }
have(){ command -v "$1" >/dev/null 2>&1; }
die(){ echo; hr; echo "ERROR: $*" >&2; echo "See log: $LOG"; hr; exit 1; }
error(){ echo; hr; echo "ERROR: $*" >&2; echo "See log: $LOG"; hr; }

read_tty() {
    local __var="$1"
    local __mode="${2-}"
    local __value=""

    if [[ "$__mode" == "silent" ]]; then
        if ! { IFS= read -rs __value < /dev/tty; } 2>/dev/null; then
            return 1
        fi
    else
        if ! { IFS= read -r __value < /dev/tty; } 2>/dev/null; then
            return 1
        fi
    fi
    printf -v "$__var" '%s' "$__value"
}

menu_select() {
    local prompt="$1"
    shift
    local -a values=()
    local -a labels=()
    local item choice i

    for item in "$@"; do
        values+=("${item%%|*}")
        labels+=("${item#*|}")
    done

    while :; do
        printf '\n%s\n' "$prompt" >&2
        for ((i = 0; i < ${#values[@]}; i++)); do
            printf '  %d) %s\n' "$((i + 1))" "${labels[$i]}" >&2
        done
        printf 'Select an option [1-%d]: ' "${#values[@]}" >&2
        if ! read_tty choice; then
            printf '\n' >&2
            return 1
        fi
        if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice >= 1 && choice <= ${#values[@]} )); then
            printf '%s' "${values[$((choice - 1))]}"
            return 0
        fi
        printf 'Invalid selection. Enter a number between 1 and %d.\n' "${#values[@]}" >&2
    done
}

prompt_input() {
    local prompt="$1"
    local default_value="${2-}"
    local answer=""

    if [[ -n "$default_value" ]]; then
        printf '%s [%s]: ' "$prompt" "$default_value" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    if ! read_tty answer; then
        printf '\n' >&2
        return 1
    fi
    if [[ -z "$answer" ]]; then
        answer="$default_value"
    fi
    printf '%s' "$answer"
}

prompt_password() {
    local prompt="$1"
    local answer=""

    printf '%s: ' "$prompt" >&2
    if ! read_tty answer silent; then
        printf '\n' >&2
        return 1
    fi
    printf '\n' >&2
    printf '%s' "$answer"
}

confirm_yes() {
    local prompt="$1"
    local answer=""

    printf '%s [y/N]: ' "$prompt" >&2
    if ! read_tty answer; then
        printf '\n' >&2
        return 1
    fi
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

detect_os(){ source /etc/os-release || true; DISTRO_ID="${ID:-unknown}"; DISTRO_VER="${VERSION_ID:-}"; section "Detected OS: ${DISTRO_ID} ${DISTRO_VER}"; }

pm_install(){
    local desc
    if [[ -n "$1" ]] && [[ "$1" =~ [[:space:]:] ]]; then
        desc="$1"
        shift
    else
        desc="Installing: $*"
    fi
    
    case "$DISTRO_ID" in
        debian|ubuntu) run "${desc}" apt-get install -y "$@" ;;
        centos|rhel|almalinux|rocky) if have dnf; then run "${desc}" dnf -y --setopt=install_weak_deps=False install "$@"; else run "${desc}" yum -y install "$@"; fi ;;
        fedora) run "${desc}" dnf -y --setopt=install_weak_deps=False install "$@" ;;
        *) die "Unsupported distro for package install: $DISTRO_ID" ;;
    esac
}

pm_update_upgrade(){
    local full="$1"
    case "$DISTRO_ID" in
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            run "Updating apt repositories" apt-get update
            run "Upgrading apt repositories" apt-get upgrade -y
            if ((full)); then
                run "apt dist-upgrade" apt-get dist-upgrade -y;
            fi
        ;;
        centos|rhel|almalinux|rocky|fedora)
            if have dnf; then
                if ! run "dnf upgrade" dnf upgrade --refresh -y; then
                    echo "dnf upgrade failed, attempting distro-sync"
                    run "dnf distro-sync" dnf distro-sync -y
                fi

                if ((full)); then
                    run "dnf dist-upgrade" dnf upgrade --allowerasing -y
                fi
            else
                run "yum makecache" yum makecache fast -y
                run "yum upgrade" yum upgrade -y
            fi
        ;;
    esac
}

install_essentials(){
    local pkgs=()

    case "$DISTRO_ID" in
        debian|ubuntu)
            pkgs=(curl apt-transport-https ca-certificates gnupg lsb-release jq unzip rsync tar file openssl procps cron diffutils)
        ;;
        fedora|centos|rhel|almalinux|rocky)
            pkgs=(curl ca-certificates gnupg jq unzip rsync tar file openssl procps cronie diffutils)
        ;;
        *) die "Distro not supported $DISTRO_ID" ;;
    esac

    pm_install "Installing essential dependencies" "${pkgs[@]}"
}

is_systemd() {
    [[ -d /run/systemd/system ]] && return 0
    local p1
    p1="$(ps -p 1 -o comm= 2>/dev/null || true)"
    [[ "$p1" = "systemd" ]] && return 0
    return 1
}

start_service(){
    local svc="$1"
    
    if is_systemd && have systemctl >/dev/null 2>&1; then
        section "Attempting to start ${svc} via systemctl"
        if systemctl enable --now "$svc" >/dev/null 2>&1 || systemctl start "$svc" >/dev/null 2>&1; then
            return 0
        fi
    fi
    
    if have rc-service >/dev/null 2>&1; then
        section "Attempting to start ${svc} via rc-service"
        if rc-service "$svc" start >/dev/null 2>&1; then
            return 0
        fi
    fi
    
    if have service >/dev/null 2>&1; then
        section "Attempting to start ${svc} via service"
        if service "$svc" start >/dev/null 2>&1; then
            return 0
        fi
    fi
    
    return 1
}

app_prepare_dir(){
    run "Ensuring app directory '${APP_DIR}' exists" bash -lc "mkdir -p '${APP_DIR}'"

    [ -z "$APP_DIR" ] && { echo "'${APP_DIR}' is empty no need to delete anything."; return 0; }
    [ "$APP_DIR" = "/" ] && { echo "Refusing to run on /"; return 1; }

    update_tmpdir=""
    css_save_methode=""

    if [[ $CHOICE == "update" ]]; then
        update_tmpdir=$(mktemp -d "${APP_DIR}/.cleanup.XXXXXX") || { echo "mktemp failed"; return 1; }

        if php "${APP_DIR}/artisan" help theme:backup --no-interaction >/dev/null 2>&1; then
            css_save_methode="php"
        else
            css_save_methode="fallback"
        fi

        if [[ "$css_save_methode" == "php" ]]; then
            if ! run "Saving dashboard theme (Methode: php)" bash -lc "cd '${APP_DIR}' && php artisan theme:backup --save"; then
                css_save_methode="fallback"
                run "Saving dashboard theme (Methode: fallback)" bash -lc "mv -- '${APP_DIR}/resources/css/' '${update_tmpdir}/' 2>/dev/null || true"
            fi
        else
            css_save_methode="fallback"
            run "Saving dashboard theme (Methode: fallback)" bash -lc "mv -- '${APP_DIR}/resources/css/' '${update_tmpdir}/' 2>/dev/null || true"
        fi

        if [[ -d "${APP_DIR}/resources/js/pages/Portal" ]]; then
            portals="$(find "${APP_DIR}/resources/js/pages/Portal" -mindepth 1 -maxdepth 1 -type d ! -iname "default" -printf '.' | wc -c)"
            if [[ "$portals" -gt 0 ]]; then
                [[ ! -d "${update_tmpdir}/Portals" ]] && mkdir -p "${update_tmpdir}/Portals"
                run "Saving dashboard portals" bash -lc "rsync -a --remove-source-files --exclude='Default' --exclude='default' '${APP_DIR}/resources/js/pages/Portal/' '${update_tmpdir}/Portals/' 2>/dev/null || true"
            else
                echo "No custom portals found to save - skipping"
            fi
        else
            echo "Portal source directory does not exist - skipping"
        fi

        [[ ! -d "${update_tmpdir}/favicon" ]] && mkdir -p "${update_tmpdir}/favicon"
        rsync -a --remove-source-files --ignore-missing-args \
            "${APP_DIR}/public/favicon.ico" \
            "${APP_DIR}/public/favicon.svg" \
            "${update_tmpdir}/favicon/" 2>/dev/null || true
        rsync -a --remove-source-files --ignore-missing-args \
            "${APP_DIR}/storage" \
            "${APP_DIR}/public" \
            "${APP_DIR}/modules_statuses.json" \
            "${APP_DIR}/.env" \
            "${update_tmpdir}/" 2>/dev/null || true
    fi

    (
        shopt -s dotglob nullglob
        for entry in "${APP_DIR}"/*; do
            [ "${entry}" = "${update_tmpdir}" ] && continue
            rm -fr -- "${entry}"
        done
    )

    if [[ $CHOICE == "update" ]]; then
        rsync -aI --remove-source-files --ignore-missing-args \
            "${update_tmpdir}/storage" \
            "${update_tmpdir}/public" \
            "${update_tmpdir}/Modules" \
            "${APP_DIR}/" 2>/dev/null || true
        mv -- "${update_tmpdir}/modules_statuses.json" "${APP_DIR}/modules_statuses.json.old" 2>/dev/null || true
        if [[ -d "${update_tmpdir}/Portals" ]]; then
            mkdir -p "${APP_DIR}/resources/js/pages/Portal"
            run "Restoring dashboard portals" bash -lc "rsync -a '${update_tmpdir}/Portals/' '${APP_DIR}/resources/js/pages/Portal/' 2>/dev/null || true"
        else
            section "No portal backup found - nothing to restore"
        fi
    fi
}

app_restore_files(){
    rsync -aI --remove-source-files --ignore-missing-args "${update_tmpdir}/.env" "${APP_DIR}/" 2>/dev/null || true
    rsync -aI --remove-source-files --ignore-missing-args "${update_tmpdir}/favicon/" "${APP_DIR}/public/" 2>/dev/null || true
    if [[ "$css_save_methode" == "fallback" ]]; then
        run "Restoring dashboard theme (Methode: fallback)" bash -lc "rsync -aI --remove-source-files --ignore-missing-args '${update_tmpdir}/css/' '${APP_DIR}/resources/css/' 2>/dev/null || true"
    fi
    rmdir -- "${update_tmpdir}" 2>/dev/null || true
}

app_merge_json(){
    local old="$1"
    local new="$2"
    local merged="$3"

    if [[ ! -f "$old" || ! -f "$new" ]]; then
        echo "both old and new files need to be present for merge. $(basename ${old}) -> $(basename ${new})"
        return 1
    fi

    section "Merging: $(basename ${old}) -> $(basename ${new})"

    jq -s '
        .[0] as $old |
        .[1] as $new |
        ( ($old|keys) + ($new|keys) | unique ) as $ks |
        reduce $ks[] as $k ( {}; .[$k] = ( if ($old | has($k)) then $old[$k] else $new[$k] end ) )
    ' "$old" "$new" > "${merged}.tmp" || { echo "Failed to merge $(basename ${old}) -> $(basename ${new})"; return 1; }

    mv -- "${merged}.tmp" "$merged"
    rm -f "$old" "$new"
    section "Merged to ${merged}"
}

load_env_into_array() {
    local file="$1"
    local -n arr_ref="$2"

    [[ -f "$file" ]] || return 0
    while IFS='=' read -r key value; do
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        key=$(echo "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        value=$(echo "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')

        if [[ "${value}" =~ ^\"(.*)\"$ ]]; then
            value="${BASH_REMATCH[1]}"
        elif [[ "${value}" =~ ^\'(.*)\'$ ]]; then
            value="${BASH_REMATCH[1]}"
        fi

        value=$(echo "${value}" | sed -e 's/\\\\/\\/g' -e 's/\\"/"/g')
        arr_ref["$key"]="$value"
    done < "$file"
}

no_apache(){
    [[ "$WEB" != "nginx" ]] && { section "No need to deactivate apache (skipping)"; return 0; }

    local pkg_name svc_name sock_name

    case "$DISTRO_ID" in
        debian|ubuntu)
            pkg_name="apache2"
            svc_name="apache2.service"
            sock_name="apache2.socket"
            ;;
        fedora|centos|rhel|almalinux|rocky)
            pkg_name="httpd"
            svc_name="httpd.service"
            sock_name="httpd.socket"
            ;;
        *)
            section "Unsupported distro ($DISTRO_ID) - cannot detect Apache"
            return 1
            ;;
    esac

    unit_exists() {
        systemctl list-unit-files "$1" >/dev/null 2>&1
    }

    package_installed() {
        case "$DISTRO_ID" in
            debian|ubuntu) dpkg -s "$1" >/dev/null 2>&1 ;;
            *) rpm -q "$1" >/dev/null 2>&1 ;;
        esac
    }

    if package_installed "$pkg_name" || unit_exists "$svc_name" || unit_exists "$sock_name" 2>/dev/null; then
        section "Found a apache cave diver, deactivating it."
        if unit_exists "$svc_name"; then
            run "stopping apache" systemctl stop "$svc_name" || true
            run "deactivating apache" systemctl disable "$svc_name" || true
        fi

        if unit_exists "$sock_name"; then
            run "stopping apache.socket" systemctl stop "$sock_name" || true
            run "deactivating apache.socket" systemctl disable "$sock_name" || true
        fi
    else
        section "No apache cave diver found"
    fi

    nginx_stop_conflicting_services
}

main_menu(){
    CHOICE="$(menu_select "Welcome to the Spartan installer. Choose an option:" \
        "install|Install Spartan" \
        "update|Update Spartan" \
        "uninstall|Delete Spartan")" || { echo "Operation cancelled."; exit 0; }
}

ask_domain(){
    if [[ -z "$DOMAIN" ]]; then
        while :; do
            DOMAIN="$(prompt_input "Enter your primary domain (e.g. example.com). This will be used for vHost, APP_URL and SSL." "")" || exit 1
            [[ -n "$DOMAIN" ]] && break
            echo "Domain is required." >&2
        done
    else
        echo "Skipping domain prompt, using provided domain."
    fi
    CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
    section "Domain set to: ${DOMAIN}"
}

ask_app_dir(){
    local default_dir="$APP_DIR"
    if [[ "$ASSUME_YES" == 1 ]]; then
        echo "Assuming yes, using default dir."
    else
        if [[ "$NONINTERACTIVE" == 0 && "$APP_DIR" == "$APP_DEFAULT_DIR" && "$USED_APP_DIR" == 0 ]]; then
            APP_DIR="$(prompt_input "Application directory (DocumentRoot = APP_DIR/public)" "$default_dir")" || exit 1
        else
            echo "Skipping app dir prompt, using provided app dir."
        fi
    fi
    section "APP_DIR set to: ${APP_DIR}"
}

ask_update_app_dir(){
    local default_dir="$APP_DIR"
    APP_DIR="$(prompt_input "Please provide the path to the application directory (where Spartan is installed)" "$default_dir")" || exit 1
    section "APP_DIR set to: ${APP_DIR}"
}

choose_webserver(){
    if [[ -z "${WEB:-}" ]]; then
        WEB="$(menu_select "Select your web server" \
            "nginx|Nginx (recommended)" \
            "apache|Apache (not supported)")" || exit 1
    else
        echo "Skipping webserver prompt, using provided webserver."
    fi
    [[ "$WEB" == "apache" ]] && exit 1
    section "Web server: ${WEB}"
}

choose_db_engine(){
    if [[ -z "${DB_ENGINE:-}" ]]; then
        DB_ENGINE="$(menu_select "Choose database server" \
            "mariadb|MariaDB Server" \
            "mysql|MySQL Server")" || exit 1
    else
        echo "Skipping database type prompt, using provided database type."
    fi
    section "DB engine: ${DB_ENGINE}"
}

DB_HOST="127.0.0.1"; DB_PORT="3306"; DB_NAME="dezerx"; DB_USER="dezer"; DB_PASS=""
db_collect(){
    if [[ "$ASSUME_YES" == 0 ]]; then
        DB_HOST="$(prompt_input "Database Host" "${DB_HOST}")" || exit 1
        DB_PORT="$(prompt_input "Database Port" "${DB_PORT}")" || exit 1
        DB_NAME="$(prompt_input "Database Name" "${DB_NAME}")" || exit 1
        DB_USER="$(prompt_input "Database User" "${DB_USER}")" || exit 1
    else
        echo "Assuming yes, using default settings for database setup"
    fi

    if [[ "$ASSUME_YES" == 1 ]]; then
        if [[ -z "$DB_PASS" ]]; then
            DB_PASS=$(openssl rand -hex 16)
            echo "Automatically generated a password for the database: ${DB_PASS}"
        fi
    else
        while :; do
            DB_PASS="$(prompt_password "Database Password (leave empty to auto-generate)")" || exit 1
            if [[ -z "$DB_PASS" ]]; then
                DB_PASS=$(openssl rand -hex 16)
                echo "No password entered, a secure password was generated for you: ${DB_PASS}"
                echo "Save it somewhere safe (it will be written to the .env file)."
                break
            fi

            local DB_PASS2
            DB_PASS2="$(prompt_password "Confirm Password")" || exit 1
            if [[ "$DB_PASS" == "$DB_PASS2" ]]; then
                break
            fi
            echo "Passwords do not match. Please try again." >&2
        done
    fi

    if [[ "$ASSUME_YES" == 0 ]]; then
        echo "Database configuration:" >&2
        echo "  Host: ${DB_HOST}" >&2
        echo "  Port: ${DB_PORT}" >&2
        echo "  Name: ${DB_NAME}" >&2
        echo "  User: ${DB_USER}" >&2
        confirm_yes "Proceed to create database and user?" || exit 1
        section "DB config confirmed: ${DB_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
    else
        section "DB config: ${DB_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
    fi
}

mysql_exec(){
    local SQL="$1"
    if mysql --protocol=socket -uroot -e "SELECT 1;" >/dev/null 2>&1; then mysql --protocol=socket -uroot -e "$SQL"; return $?; fi
    if mysql -uroot -e "SELECT 1;" >/dev/null 2>&1; then mysql -uroot -e "$SQL"; return $?; fi
    local ROOTPW
    ROOTPW="$(prompt_password "Enter MySQL/MariaDB root password")" || return 1
    mysql -uroot -p"${ROOTPW}" -e "$SQL"
}

db_create(){
    local SQL_PASS="${DB_PASS//\\/\\\\}"
    SQL_PASS="${SQL_PASS//\'/\\\'}"
    local SQL="
    CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
    CREATE USER IF NOT EXISTS '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${SQL_PASS}';
    ALTER USER '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${SQL_PASS}';
    GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${DB_HOST}' WITH GRANT OPTION;
    FLUSH PRIVILEGES;"
    section "Create database & user"
    mysql_exec "$SQL" || die "Failed to create database/user. Check root access."
}

enable_php_repo_and_update(){
    case "$DISTRO_ID" in
        debian)
            pm_install curl apt-transport-https ca-certificates gnupg lsb-release
            if ! dpkg -l | grep -q debsuryorg-archive-keyring; then
                run "Installing sury keyring (GPG key)" curl -SLo "/tmp/debsuryorg-archive-keyring.deb" https://packages.sury.org/debsuryorg-archive-keyring.deb >/dev/null
                run "Adding sury keyring (GPG key)" dpkg -i "/tmp/debsuryorg-archive-keyring.deb"
                run "Cleaning up deb file" rm -f "/tmp/debsuryorg-archive-keyring.deb"
            fi

            if ! grep -q "^deb .*packages.sury.org/php/ $(lsb_release -sc)" "/etc/apt/sources.list.d/php.list"; then
                run "Adding sury repo" bash -c "echo \"deb [signed-by=/usr/share/keyrings/debsuryorg-archive-keyring.gpg] https://packages.sury.org/php/ $(lsb_release -sc) main\" > /etc/apt/sources.list.d/php.list"
            fi
            run "Updating apt repositories" apt-get update
        ;;
        ubuntu)
            pm_install software-properties-common curl apt-transport-https ca-certificates gnupg lsb-release
            if ! grep -q "^deb .*ondrej/php" /etc/apt/sources.list /etc/apt/sources.list.d/*; then 
                run "Add PPA ondrej/php" add-apt-repository -y ppa:ondrej/php
            fi
            run "Updating apt repositories" apt-get update
        ;;
        fedora)
            pm_install dnf-plugins-core
            local MODULE_NAME="php"
            if dnf module list php | grep -q "$PHP_VER"; then
                MODULE_NAME="php:${PHP_VER}"
            else
                pm_install "Installing remi repo" "https://rpms.remirepo.net/fedora/remi-release-$(rpm -E %fedora).rpm" || true
                MODULE_NAME="php:remi-${PHP_VER}"
            fi
            run "dnf module reset php" dnf -y module reset php || true
            run "dnf module enable ${MODULE_NAME}" dnf -y module enable "${MODULE_NAME}" || true
        ;;
        centos|rhel|almalinux|rocky)
            pm_install dnf-plugins-core epel-release || true
            if have dnf; then
                pm_install "Installing Remi repo" "https://rpms.remirepo.net/enterprise/remi-release-$(rpm -E %rhel).rpm" || true
                run "dnf module reset php" dnf -y module reset php || true
                if dnf module list php | grep -q "remi-${PHP_VER}"; then
                    run "dnf module enable php:remi-${PHP_VER}" dnf -y module enable php:remi-${PHP_VER} || true
                else
                    error "PHP ${PHP_VER} not found in remi repo."
                fi
            fi
        ;;
    esac
}

install_php_stack(){
    case "$DISTRO_ID" in
        debian|ubuntu)
            enable_php_repo_and_update
            run "Install PHP stack (latest available)" apt-get install --no-install-recommends -y php${PHP_VER} php${PHP_VER}-cli php${PHP_VER}-fpm \
            php${PHP_VER}-gd php${PHP_VER}-mysql php${PHP_VER}-mbstring php${PHP_VER}-bcmath php${PHP_VER}-xml php${PHP_VER}-curl php${PHP_VER}-zip \
            php${PHP_VER}-intl php${PHP_VER}-opcache
        ;;
        fedora|centos|rhel|almalinux|rocky)
            if have dnf; then
                enable_php_repo_and_update
                run "Install PHP stack (latest available)" dnf -y install php php-cli php-fpm php-gd php-mysqlnd php-mbstring php-bcmath php-xml \
                php-curl php-zip php-intl php-opcache
            else
                pm_install php php-cli php-fpm php-gd php-mysqlnd php-mbstring php-bcmath php-xml php-curl php-zip php-intl php-opcache || true
            fi
        ;;
    esac
}

install_nodejs_lts(){
    case "$DISTRO_ID" in
        debian|ubuntu)
            run "Setup NodeSource LTS" bash -lc "curl -fsSL https://deb.nodesource.com/setup_lts.x -o /tmp/nodesource.sh && bash /tmp/nodesource.sh"
            pm_install nodejs
        ;;
        fedora)
            run "Setup NodeSource LTS (RPM)" bash -lc "curl -fsSL https://rpm.nodesource.com/setup_lts.x | bash - || true"
            pm_install nodejs || { run "Enable nodejs:lts module" dnf -y module enable nodejs:lts; pm_install nodejs; } || true
        ;;
        centos|rhel|almalinux|rocky)
            run "Setup NodeSource LTS (RPM)" bash -lc "curl -fsSL https://rpm.nodesource.com/setup_lts.x | bash - || true"
            if have dnf; then 
                pm_install nodejs || { run "Enable nodejs:18" dnf -y module enable nodejs:18; pm_install nodejs; } || true
            else 
                pm_install nodejs || true
            fi
        ;;
        *) pm_install nodejs || true ;;
    esac
    have npm || pm_install npm || true
}

install_webserver(){
    if [[ "$WEB" == "nginx" ]]; then
        case "$DISTRO_ID" in
            debian|ubuntu)
                run "Adding nginx signing key" curl -SL https://nginx.org/keys/nginx_signing.key | gpg --dearmor | tee /usr/share/keyrings/nginx-archive-keyring.gpg >/dev/null
                run "Using nginx mainline packages as default" bash -lc "cat > '/etc/apt/sources.list.d/nginx.list' <<'EOF'
deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/mainline/${DISTRO_ID} $(lsb_release -cs) nginx
EOF"

                run "Setting up nginx repository pinning" bash -lc "cat > '/etc/apt/preferences.d/99nginx' << 'EOF'
Package: *
Pin: origin nginx.org
Pin: release o=nginx
Pin-Priority: 900
EOF"

                run "Updating apt repositories" apt-get update
                pm_install nginx
            ;;
            fedora)
                pm_install nginx
            ;;
            centos|rhel|almalinux|rocky)
                run "Installing yum-utils" yum install yum-utils
                
                run "Creating /etc/yum.repos.d/nginx.repo" bash -lc " cat > '/etc/yum.repos.d/nginx.repo' <<'EOF'
[nginx-stable]
name=nginx stable repo
baseurl=http://nginx.org/packages/centos/$releasever/$basearch/
gpgcheck=1
enabled=1
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true

[nginx-mainline]
name=nginx mainline repo
baseurl=http://nginx.org/packages/mainline/centos/$releasever/$basearch/
gpgcheck=1
enabled=0
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true
EOF"
                run "Enabling nginx mainline packages" yum-config-manager --enable nginx-mainline
                run "installing nginx" sudo yum install nginx
            ;;
        esac
        run "Starting nginx" systemctl start nginx || true
    elif [[ "$WEB" == "apache" ]]; then
        case "$DISTRO_ID" in
            debian|ubuntu) pm_install apache2 ;;
            fedora|centos|rhel|almalinux|rocky) pm_install httpd ;;
        esac
        if [[ -d /etc/apache2 ]]; then
            run "Enable Apache modules" bash -lc "a2enmod proxy proxy_fcgi setenvif rewrite headers expires || true"
            run "Restart Apache" systemctl restart apache2
        fi
    fi
}

install_db_engine(){
    if [[ "$DB_ENGINE" == "mariadb" ]]; then
        case "$DISTRO_ID" in
            debian|ubuntu|fedora|centos|rhel|almalinux|rocky) pm_install mariadb-server mariadb-client || pm_install mariadb-server ;;
        esac
        run "Enable/start MariaDB" bash -lc "systemctl enable --now mariadb || systemctl enable --now mariadb.service || true"
    else
        case "$DISTRO_ID" in
            debian|ubuntu) pm_install mysql-server mysql-client; run "Enable/start MySQL" systemctl enable --now mysql || true ;;
            fedora) pm_install @mysql || pm_install community-mysql-server || pm_install mysql-server || true; run "Enable/start mysqld" systemctl enable --now mysqld || true ;;
            centos|rhel|almalinux|rocky) pm_install @mysql:8.0 || pm_install community-mysql-server || pm_install mysql-server || true; run "Enable/start mysqld" systemctl enable --now mysqld || true ;;
        esac
    fi
    have mysql || pm_install mariadb-client || pm_install mysql-client || true
}

install_composer(){
    if have composer >/dev/null 2>&1; then
        section "Composer already installed. $(command -v composer)"
        return 0
    fi
    
    run "Install composer" bash -lc "curl -fsSL https://getcomposer.org/composer-stable.phar -o /usr/local/bin/composer"
    run "Making composer executable" bash -lc "chmod +x /usr/local/bin/composer || true"
    
    if [[ ! -e "/usr/bin/composer" ]]; then
        run "Creating a symlink from /usr/local/bin/composer -> /usr/bin/composer" ln -sf /usr/local/bin/composer /usr/bin/composer || true
    fi
    
    if have composer >/dev/null 2>&1; then
        section "Composer installed. $(command -v composer)"
        return 0
    fi
    
    local temp_installer
    temp_installer="$(mktemp)"
    
    run "Downloading composer installer." bash -lc "curl -fsSL https://getcomposer.org/installer -o '${temp_installer}'"
    run "Running composer installer" bash -lc "php '${temp_installer}' --install-dir=/usr/local/bin --filename=composer"
    
    rm -f "${temp_installer}" || true
    
    if have composer >/dev/null 2>&1; then
        section "Composer installed. $(command -v composer)"
        return 0
    fi
    
    echo -e "Failed to install composer."
    return 1
}

download_and_extract(){
    local TMPDIR ARCHIVE EXTRACT SRC TOP_COUNT

    TMPDIR="$(mktemp -d)"
    ARCHIVE="${TMPDIR}/spartan.zip"

    section "Download Spartan project archive"
    if ! run "Download Spartan project package" curl -fL "$PACKAGE_URL" -o "$ARCHIVE"; then
        rm -rf "$TMPDIR"
        error "Failed to download project archive from ${PACKAGE_URL}."
        return 1
    fi

    if ! unzip -tq "$ARCHIVE" >/dev/null 2>&1; then
        rm -rf "$TMPDIR"
        error "Downloaded file is not a valid zip archive."
        return 1
    fi

    EXTRACT="${TMPDIR}/extract"
    mkdir -p "$EXTRACT"
    run "Extract application archive (zip)" unzip -q "$ARCHIVE" -d "$EXTRACT"

    SRC="$EXTRACT"
    TOP_COUNT="$(find "$EXTRACT" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
    if [[ "$TOP_COUNT" -eq 1 ]]; then
        SRC="$(find "$EXTRACT" -mindepth 1 -maxdepth 1 -type d | head -n1)"
    fi

    app_prepare_dir

    section "Sync application to ${APP_DIR}"
    rsync -aI --remove-source-files --ignore-missing-args "$SRC"/ "${APP_DIR}/"

    if [[ $CHOICE == "update" ]]; then
        app_restore_files
    elif [[ -d "${update_tmpdir:-}" ]]; then
        rmdir -- "${update_tmpdir}" 2>/dev/null || true
    fi

    rm -rf "$TMPDIR"

    [[ -f "${APP_DIR}/composer.json" ]] || { error "composer.json missing after extraction; invalid package?"; exit 1; }
    echo "App synced to ${APP_DIR}"
}

find_php_fpm_service(){ systemctl list-unit-files --type=service | awk '/php.*-fpm\.service/ {print $1}' | sort -r | head -n1; }
php_minor(){ php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo "${PHP_VER}"; }
start_php_fpm(){
    local svc; svc="$(find_php_fpm_service)"
    if [[ -n "$svc" ]]; then run "Enable/start ${svc}" systemctl enable --now "$svc"; else run "Enable/start php-fpm (generic)" systemctl enable --now php-fpm || true; fi
}
restart_php_fpm(){
    local svc; svc="$(find_php_fpm_service)"
    if [[ -n "$svc" ]]; then run "Restart ${svc}" systemctl restart "$svc" || true; else run "Restart php-fpm (generic)" systemctl restart php-fpm || true; fi
}
php_fpm_socket(){
    for s in /run/php/php"$(php_minor)"-fpm.sock /run/php/php*-fpm.sock /var/run/php/php*-fpm.sock /run/php/php-fpm.sock /var/run/php/php-fpm.sock /run/php-fpm/www.sock; do
        [[ -S "$s" ]] && { echo "unix:$s"; return 0; }
    done
    echo "unix:/run/php/php-fpm.sock"
}
php_fpm_find_conf(){
    local candidates=()
    
    case "$DISTRO_ID" in
        debian|ubuntu)
            candidates+=("/etc/php/$(php_minor)/fpm/pool.d/www.conf")
            shopt -s nullglob
            candidates+=(/etc/php/*/fpm/pool.d/www.conf)
            shopt -u nullglob
        ;;
        fedora|centos|rhel|almalinux|rocky)
            candidates+=("/etc/php-fpm.d/www.conf")
        ;;
    esac
    
    for cf in "${candidates[@]}"; do
        [[ -f "$cf" ]] && { echo "$cf"; return 0; }
    done
    
    return 1
}
php_find_fpm_conf_dir(){
    local candidates=()
    
    case "$DISTRO_ID" in
        debian|ubuntu)
            candidates+=("/etc/php/$(php_minor)/fpm/conf.d")
            shopt -s nullglob
            candidates+=(/etc/php/*/fpm/conf.d)
            shopt -u nullglob
        ;;
        fedora|centos|rhel|almalinux|rocky)
            candidates+=("/etc/php.d")
        ;;
    esac
    
    for dir in "${candidates[@]}"; do
        [[ -d "$dir" ]] && { echo "$dir"; return 0; }
    done
    
    return 1
}

prepare_ioncube(){
    local PHPV ARCH URL TMP TAR SO DST CUR_VER NEW_VER INI
    PHPV="$(php_minor)"

    case "$(uname -m)" in
        x86_64) ARCH="x86-64" ;;
        aarch64|arm64) ARCH="aarch64" ;;
        *) die "ionCube: unsupported architecture $(uname -m)" ;;
    esac

    URL="https://downloads.ioncube.com/loader_downloads/ioncube_loaders_lin_${ARCH}.tar.gz"
    TMP="$(mktemp -d)"
    TAR="$TMP/ioncube.tar.gz"
    trap 'rm -rf "${TMP:-}"' RETURN

    run "Download IonCube" curl -fsSL "$URL" -o "$TAR"
    if [[ -f "$TAR" ]]; then
        run "Extrat IonCube" tar -xzf "$TAR" -C "$TMP"
    else
        die "Archive of IonCube loader for PHP ${PHPV} not found."
    fi

    SO="$TMP/ioncube/ioncube_loader_lin_${PHPV}.so"
    [[ -f "$SO" ]] || die "IonCube loader for PHP ${PHPV} not found in extracted archive."

    NEW_VER="$(php -n -d "zend_extension=$SO" -r 'echo function_exists("ioncube_loader_version")?ioncube_loader_version():"0";' 2>/dev/null || true)"
    CUR_VER="$(php -r 'echo function_exists("ioncube_loader_version")?ioncube_loader_version():"0";' 2>/dev/null || true)"
    DST="${IONCUBE_DIR}/ioncube_loader_lin_${PHPV}.so"

    [[ ! -d $IONCUBE_DIR ]] && run "Ensuring ionCube dir exists" bash -lc "install -d '$IONCUBE_DIR'"

    if [[ "$(printf '%s\n' "$CUR_VER" "$NEW_VER" | sort -V | tail -n1)" != "$CUR_VER" ]]; then
        echo "Updating IonCube loader from $CUR_VER -> $NEW_VER"
        run "Uninstalling all old INI files" bash -lc "find /etc/php* -type f -name '*ioncube*.ini' -exec rm -f {} +"
        run "Uninstalling all old IonCube loader" bash -lc "rm -f /usr/local/ioncube/ioncube_loader_lin_*.so"
        run "Installing IonCube ${NEW_VER}" bash -lc "install -m 0644 '$SO' '$DST'"
    else
        run "Installing ionCube ${NEW_VER}" bash -lc "install -m 0644 '$SO' '$DST'"
    fi

    INI="zend_extension=/usr/local/ioncube/ioncube_loader_lin_${PHPV}.so"
    if [[ -d "/etc/php/${PHPV}/cli/conf.d" ]]; then
        run "Write ionCube ini (CLI)" bash -lc "echo '$INI' > /etc/php/${PHPV}/cli/conf.d/00-ioncube.ini"
        [[ -d "/etc/php/${PHPV}/fpm/conf.d" ]] && run "Write ionCube ini (FPM)" bash -lc "echo '$INI' > /etc/php/${PHPV}/fpm/conf.d/00-ioncube.ini"
        [[ -d "/etc/php/${PHPV}/apache2/conf.d" ]] && run "Write ionCube ini (Apache)" bash -lc "echo '$INI' > /etc/php/${PHPV}/apache2/conf.d/00-ioncube.ini"
    elif [[ -d "/etc/php.d" ]]; then
        run "Write ionCube ini (/etc/php.d)" bash -lc "echo '$INI' > /etc/php.d/00-ioncube.ini"
    fi

    restart_php_fpm
}

nginx_layout_detect(){
    NGINX_AVAIL="/etc/nginx/sites-available"
    NGINX_ENABLED="/etc/nginx/sites-enabled"
    if [[ -d "$NGINX_AVAIL" && -d "$NGINX_ENABLED" ]]; then
        NGINX_MODE="debian"
        NGINX_CONF_PATH="$NGINX_AVAIL/dezerx.conf"
    else
        NGINX_MODE="rhel"
        NGINX_CONF_PATH="/etc/nginx/conf.d/dezerx.conf"
    fi
    section "NGINX layout: ${NGINX_MODE} (conf: ${NGINX_CONF_PATH})"
}

nginx_remove_defaults(){
    local avail="/etc/nginx/sites-available/default"
    local enabled="/etc/nginx/sites-enabled/default"
    local confd="/etc/nginx/conf.d/default.conf"
    
    for f in "$avail" "$enabled" "$confd"; do
        if [[ -e "$f" || -L "$f" ]]; then
            run "Removed default NGINX conf ($f)" rm -f "$f"
        fi
    done
}

nginx_enable_site(){
    if [[ "$NGINX_MODE" == "debian" && -n "$NGINX_ENABLED" ]]; then
        run "Enable site (symlink)" ln -sf "$NGINX_CONF_PATH" "$NGINX_ENABLED/dezerx.conf"
    fi
}

nginx_stop_conflicting_services(){
    local svc
    for svc in caddy apache2 httpd lighttpd lsws openlitespeed; do
        if systemctl cat "$svc" >/dev/null 2>&1; then
            if systemctl is-active --quiet "$svc" || systemctl is-enabled --quiet "$svc" 2>/dev/null; then
                section "Stopping conflicting web server: ${svc}"
                run "Stop ${svc}.service" systemctl stop "$svc" || true
                run "Disable ${svc}.service" systemctl disable "$svc" || true
            fi
        fi
    done
}

nginx_listen_conflicts(){
    if ! command -v ss >/dev/null 2>&1; then
        return 0
    fi
    ss -ltnp 2>/dev/null | awk 'NR>1 && ($4 ~ /:80$/ || $4 ~ /:443$/) && $0 !~ /"nginx"/ {print $0}'
}

nginx_print_failure(){
    section "NGINX failed to start. Diagnostics:"
    systemctl status nginx --no-pager -l 2>&1 | tail -n 30 || true
    journalctl -u nginx -n 30 --no-pager 2>&1 || true
    if command -v ss >/dev/null 2>&1; then
        section "Processes listening on ports 80/443:"
        ss -ltnp 2>/dev/null | awk 'NR==1 || $4 ~ /:80$/ || $4 ~ /:443$/' || true
    fi
}

ensure_nginx_running(){
    nginx_stop_conflicting_services

    local conflicts
    conflicts="$(nginx_listen_conflicts || true)"
    if [[ -n "$conflicts" ]]; then
        section "Port 80/443 is occupied by another process:"
        printf '%s\n' "$conflicts"
        die "Stop the process using port 80/443 and run the installer again."
    fi

    if ! run "Enable/start nginx" systemctl enable --now nginx; then
        nginx_print_failure
        die "NGINX could not be started."
    fi
    if ! run "Restart nginx" systemctl restart nginx; then
        nginx_print_failure
        die "NGINX could not be restarted."
    fi
}

configure_nginx_http_only(){
    local sock; sock="$(php_fpm_socket)"
    nginx_layout_detect
    nginx_remove_defaults
    
  run "Write NGINX HTTP-only vHost for ${DOMAIN}" bash -lc "cat >'$NGINX_CONF_PATH' <<'EOF'
server {
    listen 80;
    server_name ${DOMAIN};
    client_max_body_size 100m;

    root ${APP_DIR}/public;
    index index.php index.html;

    access_log /var/log/nginx/dezerx.app-access.log;
    error_log  /var/log/nginx/dezerx.app-error.log error;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass ${sock};
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY \"\";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF"
    nginx_enable_site
    start_php_fpm
    if ! run "Test nginx configuration" nginx -t; then
        nginx_print_failure
        die "NGINX configuration test failed."
    fi
    ensure_nginx_running
}

configure_nginx_ssl(){
    local sock; sock="$(php_fpm_socket)"
    nginx_layout_detect
    nginx_remove_defaults
  run "Write NGINX SSL vHost for ${DOMAIN}" bash -lc "cat >'$NGINX_CONF_PATH' <<'EOF'
server {
    listen 80;
    server_name ${DOMAIN};
    return 301 https://\$server_name\$request_uri;
}

server {
    listen 443 ssl;
    http2 on;
    server_name ${DOMAIN};
    client_max_body_size 100m;

    root ${APP_DIR}/public;
    index index.php index.html;

    access_log /var/log/nginx/dezerx.app-access.log;
    error_log  /var/log/nginx/dezerx.app-error.log error;

    client_max_body_size 100m;
    client_body_timeout 120s;

    sendfile off;

    ssl_certificate ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;
    ssl_session_cache shared:SSL:10m;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384";
    ssl_prefer_server_ciphers on;

    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection \"1; mode=block\";
    add_header X-Robots-Tag none;
    add_header Content-Security-Policy \"frame-ancestors 'self'\";
    add_header X-Frame-Options DENY;
    add_header Referrer-Policy same-origin;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass ${sock};
        fastcgi_index index.php;
        fastcgi_param PHP_VALUE \"upload_max_filesize=100M \\n post_max_size=100M \\n max_execution_time=300\";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY \"\";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
        include /etc/nginx/fastcgi_params;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF"
    if [[ "$NGINX_MODE" == "debian" ]]; then
        run "Enable site (symlink)" nginx_enable_site
    fi
    start_php_fpm
    if ! run "Test nginx configuration" nginx -t; then
        nginx_print_failure
        die "NGINX configuration test failed."
    fi
    ensure_nginx_running
}

detect_web_user_group(){
    local user="" group="" proc_user pid candidates conf_file detection_method=""
    APP_USER="$APP_USER_DEFAULT"; APP_GROUP="$APP_GROUP_DEFAULT"
    
    if [[ "$WEB" == "nginx" ]]; then
        conf_file=(/etc/nginx/nginx.conf)
        for cfg in "${conf_file[@]}"; do
            [[ -f "$cfg" ]] || continue
            user="$(grep -i '^[[:space:]]*user[[:space:]]' ${cfg} | grep -v '^[[:space:]]*#' | awk '{print $2}' | tr -d ';' || true)"
            group="$(grep -i '^[[:space:]]*user[[:space:]]' ${cfg} | grep -v '^[[:space:]]*#' | awk '{print $3}' | tr -d ';' || true)"
            [[ -z "$group" ]] && group="$(id -gn "$user" 2>/dev/null || echo "$user")"
            if [[ -n "$user" ]]; then
                detection_method="config file"
                break
            fi
        done
    else
        conf_file=(/etc/apache2/apache2.conf /etc/httpd/conf/httpd.conf)
        for cfg in "${conf_file[@]}"; do
            [[ -f "$cfg" ]] || continue
            user="$(grep -i '^[[:space:]]*User[[:space:]]' ${cfg} | grep -v '^[[:space:]]*#' | awk '{print $2}' | tr -d ';' || true)"
            group="$(grep -i '^[[:space:]]*Group[[:space:]]' ${cfg} | grep -v '^[[:space:]]*#' | awk '{print $2}' | tr -d ';' || true)"
            [[ -z "$group" ]] && group="$(id -gn "$user" 2>/dev/null || echo "$user")"
            if [[ -n "$user" ]]; then
                detection_method="config file"
                break
            fi
        done
    fi

    if [[ "$WEB" == "nginx" ]]; then
        candidates=(www-data nginx www)
    else
        candidates=(apache2 httpd apache)
    fi
    
    if [[ -z "${user}" || -z "${group}" ]]; then
        if command -v systemctl >/dev/null 2>&1; then
            for svc in "${candidates[@]}"; do
                if systemctl is-active --quiet "$svc" >/dev/null 2>&1; then
                    if ! systemctl list-unit-files --type=service --all | grep -qw "${svc}.service"; then
                        continue
                    fi
                    
                    pid="$(systemctl show -p MainPID --value "$svc" 2>/dev/null || true)"
                    if [[ -n "$pid" && "$pid" -gt 0 ]]; then
                        user="$(ps -o user= -p "$pid" 2>/dev/null | awk '{print $1}' || true)"
                    fi
                    
                    if [[ "$user" == "root" || -z "$user" ]]; then
                        if command -v pgrep >/dev/null 2>&1 && pgrep -x "$svc" >/dev/null 2>&1; then
                            proc_user="$(ps -o user= -C "$svc" 2>/dev/null | awk '{print $1}' | grep -v "^root$" | head -n1 || true)"
                            [[ -n $proc_user ]] && user="$proc_user"
                        fi
                    fi
                    
                    if [[ -n "$user" ]]; then
                        group="$(id -gn "$user" 2>/dev/null || echo "$user")"
                        detection_method="candidates + systemctl"
                        break
                    fi
                fi
            done
        fi
    fi

    if [[ -z "${user}" || -z "${group}" ]]; then
        for u in "${candidates[@]}"; do
            if id "$u" >/dev/null 2>&1; then
                user="$u"
                group="$(id -gn "$user" 2>/dev/null || echo "$user")"
                detection_method="candidates + id"
                break
            fi
        done
    fi
    
    if [[ -z "${user}" || -z "${group}" ]]; then
        user="$APP_USER_DEFAULT"
        group="$APP_GROUP_DEFAULT"
        detection_method="defaults"
    fi
    
    APP_USER="${user}"
    APP_GROUP="${group}"
    
    section "Using web user/group: ${APP_USER}:${APP_GROUP} (method=${detection_method})"
}

config_php_fpm(){
    local cfg; cfg="$(php_fpm_find_conf)"
    local sock; sock="$(php_fpm_socket)"
    run "Updating user to ${APP_USER} in: ${cfg}" sed -Ei "s|^[[:space:]]*;?[[:space:]]*user.*|user = ${APP_USER}|" "${cfg}"
    run "Updating group to ${APP_GROUP} in: ${cfg}" sed -Ei "s|^[[:space:]]*;?[[:space:]]*group.*|group = ${APP_GROUP}|" "${cfg}"

    run "Updating listen user to ${APP_USER} in: ${cfg}" sed -Ei "s|^[[:space:]]*;?[[:space:]]*listen\.owner.*|listen.owner = ${APP_USER}|" "${cfg}"
    run "Updating listen group to ${APP_GROUP} in: ${cfg}" sed -Ei "s|^[[:space:]]*;?[[:space:]]*listen\.group.*|listen.group = ${APP_GROUP}|" "${cfg}"
    restart_php_fpm
}

config_upload_limits(){
    local fpm_dir cli_dir
    fpm_dir="$(php_find_fpm_conf_dir)"
    cli_dir="${fpm_dir%/fpm/conf.d}/cli/conf.d"

    run "Create PHP upload limit config (FPM)" bash -c "cat > '${fpm_dir}/99-spartan-uploads.ini' <<EOF
upload_max_filesize = 100M
post_max_size = 100M
memory_limit = 512M
max_execution_time = 300
max_input_time = 300
EOF"

    if [[ -d "${cli_dir}" ]]; then
        run "Create PHP upload limit config (CLI)" bash -c "cat > '${cli_dir}/99-spartan-uploads.ini' <<EOF
upload_max_filesize = 100M
post_max_size = 100M
EOF"
    fi

    restart_php_fpm
}

config_opcache(){
    local ini_file; ini_file="$(php_find_fpm_conf_dir)/10-opcache-custom.ini"

    if [[ -f "${ini_file}" ]]; then
        section "Updating OPcache configuration"
        run "Removing existing OPcache config" rm -f "${ini_file}" || true
        run "Creating OPcache configuration file at: ${ini_file}" touch "${ini_file}" || true
    else
        section "Configuring OPcache"
        run "Creating OPcache configuration file at: ${ini_file}" touch "${ini_file}" || true
    fi

    run "writing OPcache config" bash -c "cat > '${ini_file}' <<EOF
opcache.enable=1
opcache.enable_cli=1

opcache.memory_consumption=512

opcache.interned_strings_buffer=16

opcache.max_accelerated_files=10000

opcache.validate_timestamps=0
opcache.revalidate_freq=2

opcache.fast_shutdown=1

opcache.save_comments=1
EOF"
}

env_write_value(){
    local key="$1" value="$2"
    local env_file="${3:-${APP_DIR:-/var/www/spartan}/.env}"
    local formatted

    if [[ "$value" =~ [^a-zA-Z0-9_./-] ]]; then
        local escaped_value
        escaped_value=$(printf '%s' "$value" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
        formatted="${key}=\"${escaped_value}\""
    else
        formatted="${key}=${value}"
    fi

    [[ ! -f "$env_file" ]] && touch "$env_file"

    section "Writing to .env"

    if grep -qE "^${key}=" "$env_file"; then
        echo -e "Updating ${key}"
        local sed_formatted="${formatted//\\/\\\\}"
        sed_formatted="${sed_formatted//&/\\&}"
        sed_formatted="${sed_formatted//|/\\|}"
        sed -i -E "s|^${key}=.*|${sed_formatted}|g" "$env_file"
    else
        echo -e "Adding ${key}"
        printf '%s\n' "$formatted" >> "$env_file"
    fi
}

app_env_setup(){
    APP_KEY=${APP_KEY:-}
    if [[ ! -f "${APP_DIR}/.env" && -f "${APP_DIR}/.env.example" ]]; then
        run "Copy .env.example -> .env" cp "${APP_DIR}/.env.example" "${APP_DIR}/.env"
        
        local envfile="${APP_DIR}/.env"
        local lines=0
        lines=$(wc -l < "${envfile}" 2>/dev/null || echo 0)
        if (( lines > 4 )); then
            run "Removing the last 4 lines of the .env" bash -lc "head -n -4 '${envfile}' > '${envfile}.tmp' && mv -f '${envfile}.tmp' '${envfile}'"
        fi
    elif [[ ! -f "${APP_DIR}/.env" ]]; then
        run "Create empty .env" touch "${APP_DIR}/.env"
    fi
    
    env_write_value "APP_NAME" "DezerX Spartan"
    env_write_value "APP_ENV" "production"
    env_write_value "APP_DEBUG" "false"
    env_write_value "APP_URL" "http://${DOMAIN}"
    env_write_value "DB_CONNECTION" "mysql"
    env_write_value "DB_HOST" "${DB_HOST}"
    env_write_value "DB_PORT" "${DB_PORT}"
    env_write_value "DB_DATABASE" "${DB_NAME}"
    env_write_value "DB_USERNAME" "${DB_USER}"
    env_write_value "DB_PASSWORD" "${DB_PASS}"
}

app_install_steps(){
    COMPOSER_CMD="$(command -v composer || echo 'php /usr/local/bin/composer')"
    [[ -f "${APP_DIR}/composer.json" ]] && run "composer install" bash -lc "cd '${APP_DIR}' && COMPOSER_ALLOW_SUPERUSER=1 '${COMPOSER_CMD}' install --no-dev --optimize-autoloader -n --prefer-dist"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm install" bash -lc "cd '${APP_DIR}' && npm install"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm run build" bash -lc "cd '${APP_DIR}' && npm run build"
    app_maintenance_on
    run "php artisan key:generate" bash -lc "cd '${APP_DIR}' && php artisan key:generate --force"
    run "php artisan migrate --force" bash -lc "cd '${APP_DIR}' && php artisan migrate --force"
    run "php artisan db:seed --force" bash -lc "cd '${APP_DIR}' && php artisan db:seed --force"
    run "php artisan storage:link" bash -lc "cd '${APP_DIR}' && php artisan storage:link"
}

app_update_steps(){
    COMPOSER_CMD="$(command -v composer || echo 'php /usr/local/bin/composer')"
    [[ -f "${APP_DIR}/composer.json" ]] && run "composer install" bash -lc "cd '${APP_DIR}' && COMPOSER_ALLOW_SUPERUSER=1 '${COMPOSER_CMD}' install --no-dev --optimize-autoloader -n --prefer-dist"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm install" bash -lc "cd '${APP_DIR}' && npm install"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm run build" bash -lc "cd '${APP_DIR}' && npm run build"
    app_maintenance_on
    run "php artisan migrate --force" bash -lc "cd '${APP_DIR}' && php artisan migrate --force"
    run "php artisan db:seed --force" bash -lc "cd '${APP_DIR}' && php artisan db:seed --force"
    run "php artisan storage:link" bash -lc "cd '${APP_DIR}' && php artisan storage:link"
    if [[ "$css_save_methode" == "php" ]]; then
        run "Restoring dashboard theme (Methode: php)" bash -lc "cd '${APP_DIR}' && php artisan theme:backup --restore"
        run "npm run build" bash -lc "cd '${APP_DIR}' && npm run build"
    fi
    run "php artisan optimize:clear" bash -lc "cd '${APP_DIR}' && php artisan optimize:clear"
}

app_restore_steps(){
    COMPOSER_CMD="$(command -v composer || echo 'php /usr/local/bin/composer')"
    [[ -f "${APP_DIR}/composer.json" ]] && run "composer install" bash -lc "cd '${APP_DIR}' && COMPOSER_ALLOW_SUPERUSER=1 '${COMPOSER_CMD}' install --no-dev --optimize-autoloader -n --prefer-dist"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm install" bash -lc "cd '${APP_DIR}' && npm install"
    [[ -f "${APP_DIR}/package.json"  ]] && run "npm run build" bash -lc "cd '${APP_DIR}' && npm run build"
    run "php artisan migrate --force" bash -lc "cd '${APP_DIR}' && php artisan migrate --force"
    run "php artisan storage:link" bash -lc "cd '${APP_DIR}' && php artisan storage:link"
}

apply_permissions(){
    run "Set ownership to ${APP_USER}:${APP_GROUP}" chown -R "${APP_USER}:${APP_GROUP}" "${APP_DIR}"
    run "Set permissions 755" chmod -R 755 "${APP_DIR}"
    [[ -d "${APP_DIR}/storage" ]] && run "storage perms" chmod -R ug+rwX "${APP_DIR}/storage" || true
    [[ -d "${APP_DIR}/bootstrap/cache" ]] && run "bootstrap/cache perms" chmod -R ug+rwX "${APP_DIR}/bootstrap/cache" || true
}

ensure_cron_running(){
    local cron_svc
    
    case "$DISTRO_ID" in
        debian|ubuntu) cron_svc="cron" ;;
        fedora|centos|rhel|almalinux|rocky) cron_svc="crond" ;;
        *) cron_svc="crond" ;;
    esac
    
    if start_service "$cron_svc"; then
        section "Cron service started. (${cron_svc})"
        return 0
    fi
    
    echo -e "Failed to start cron (${cron_svc}). please install & setup cron manually"
    return 1
}

setup_cron(){
    local cron_line="* * * * * cd ${APP_DIR} && php artisan schedule:run >> /dev/null 2>&1"
    local escaped_app_dir=$(printf '%s\n' "${APP_DIR}" | sed 's/[][\.*^$(){}?+|/]/\\&/g')
    local match_regex="cd ${escaped_app_dir} .*artisan schedule:run"
    ensure_cron_running
    if have crontab >/dev/null 2>&1; then
        local tmp_file=$(mktemp)
        run "Install cron for scheduler" bash -lc "
            (crontab -l 2>/dev/null || true) | sed '\\|${match_regex}|d' > \"${tmp_file}\"
            echo -e \"${cron_line}\" >> \"${tmp_file}\"
            crontab \"${tmp_file}\"
            rm -f \"${tmp_file}\"
        "
    fi
}

setup_systemd_queue(){
    if [[ -f "/etc/systemd/system/dezerx.service" ]]; then
        run "Removing duplicate/old dezerx.service file" rm -f "/etc/systemd/system/dezerx.service"
    fi

    local svc="/etc/systemd/system/dezerx.service"
  run "Create systemd service dezerx.service" bash -lc "cat >'$svc' <<EOF
[Unit]
Description=Laravel Queue Worker for DezerX
After=network.target

[Service]
User=${APP_USER}
Group=${APP_GROUP}
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/php ${APP_DIR}/artisan queue:work --queue=critical,high,medium,default,low --sleep=3 --tries=3
Restart=always
RestartSec=5
StartLimitBurst=3
StartLimitIntervalSec=60
StandardOutput=syslog
StandardError=syslog
SyslogIdentifier=dezerx-worker

[Install]
WantedBy=multi-user.target
EOF"
    run "Enable & start dezerx.service" bash -lc "systemctl daemon-reload && systemctl enable dezerx.service && systemctl restart dezerx.service || true"
}

install_certbot_pkgs(){
    case "$DISTRO_ID" in
        debian|ubuntu)
            if [[ "$WEB" == "nginx" ]]; then
                pm_install certbot python3-certbot-nginx || pm_install certbot || true
            else
                pm_install certbot python3-certbot-apache || pm_install certbot || true
            fi
        ;;
        fedora|centos|rhel|almalinux|rocky)
            if [[ "$WEB" == "nginx" ]]; then
                pm_install certbot python3-certbot-nginx || pm_install certbot || true
            else
                pm_install certbot python3-certbot-apache || pm_install certbot || true
            fi
        ;;
    esac
}

run_certbot_webroot(){
    run "Obtain certificate for ${DOMAIN} (webroot: ${APP_DIR}/public)" \
    bash -lc "certbot certonly --non-interactive --agree-tos -m admin@${DOMAIN} --webroot -w '${APP_DIR}/public' -d '${DOMAIN}' || true"
}

create_self_signed_certs(){
    local local_cert_dir="/etc/certs/spartan/${DOMAIN}"
    local priv_key_path="${local_cert_dir}/privkey.pem"
    local cert_path="${local_cert_dir}/fullchain.pem"

    run "Creating dir for self-signed certificate" mkdir -p "${local_cert_dir}"

    run "Generating a self-signed certificate for ${DOMAIN}" \
    openssl req -x509 -nodes -sha256 -days 365 \
    -newkey rsa:4096 \
    -subj "/O=DezerX Spartan - Bauer Kuke EDV GBR/CN=*.${DOMAIN}" \
    -keyout "${priv_key_path}" \
    -out "${cert_path}"

    if [[ -f "${priv_key_path}" && -f "${cert_path}" ]]; then
        section "Self-signed certificates created at ${local_cert_dir}"
        run "Making '${local_cert_dir}' only accessible by owner and group" chmod -R 640 "${local_cert_dir}"
        run "Allowing ${WEB} access to '${local_cert_dir}' (${APP_USER}:${APP_GROUP})" chown -R "${APP_USER}:${APP_GROUP}" "${local_cert_dir}"
        CERT_DIR="${local_cert_dir}"
    else
        section "Failed to generate a self-signed cert for ${DOMAIN}"
    fi
}

flip_app_url_to_https(){
    if [[ -f "${APP_DIR}/.env" ]]; then
        section "Flip APP_URL to https://${DOMAIN}"
        sed -i "s|^APP_URL=.*|APP_URL=https://${DOMAIN}|g" "${APP_DIR}/.env" || true
        if [[ -f "${APP_DIR}/artisan" ]]; then
            run "artisan config:clear" bash -lc "cd '${APP_DIR}' && php artisan config:clear || true"
            run "artisan config:cache" bash -lc "cd '${APP_DIR}' && php artisan config:cache || true"
        fi
    fi
}

app_maintenance_on(){
    if [[ -f "${APP_DIR}/artisan" ]]; then
        run "artisan down (maintenance mode)" bash -lc "cd '${APP_DIR}' && php artisan down || true"
    fi
}

app_maintenance_off(){
    if [[ -f "${APP_DIR}/artisan" ]]; then
        run "artisan up (end maintenance mode)" bash -lc "cd '${APP_DIR}' && php artisan up || true"
    fi
}

create_ioncube_backup() {
    local listf backup_path="${BACKUP_DIR}/spartan_ioncube_backup_$(date +%Y%m%d%H%M%S)"
    IONCUBE_BACKUP_FILE="${backup_path}.tar.gz"

    section "Creating backup of ${IONCUBE_DIR} at ${IONCUBE_BACKUP_FILE}"

    listf="${BACKUP_DIR}/ioncube_filelist.txt"
    : > "$listf"
    if [[ -d "$IONCUBE_DIR" ]]; then
        printf '%s\n' "$IONCUBE_DIR" >> "$listf"
        find "$IONCUBE_DIR" -maxdepth 1 -type f -name 'ioncube_loader_lin_*.so' -print >> "$listf"
    fi

    if [[ -s "$listf" ]]; then
        sed 's#^/##' "$listf" | tar -czf "$IONCUBE_BACKUP_FILE" -C / -T - || die "Failed to create ioncube backup." 
        echo "Backup created at: $IONCUBE_BACKUP_FILE" | tee -a "$LOG"
        rm -f "$listf"
    else
        echo "Nothing to back up in ${IONCUBE_DIR}." | tee -a "$LOG"
    fi
}

create_php_backup() {
    local listf backup_path="${BACKUP_DIR}/spartan_php_backup_$(date +%Y%m%d%H%M%S)"
    PHP_BACKUP_FILE="${backup_path}.tar.gz"

    section "Creating backup of PHP at ${PHP_BACKUP_FILE}"

    listf="${BACKUP_DIR}/php_filelist.txt"
    : > "$listf"

    find /etc/php* -type f -name '*ioncube*.ini' -print 2>/dev/null >> "$listf" || true

    if [[ -s "$listf" ]]; then
        sed 's#^/##' "$listf" | tar -czf "$PHP_BACKUP_FILE" -C / -T - || die "Failed to create php backup."
        echo "Backup created at: $PHP_BACKUP_FILE" | tee -a "$LOG"
        rm -f "$listf"
    else
        echo "Nothing to back up in /etc/php*." | tee -a "$LOG"
    fi
}

create_app_backup() {
    local app_basename backup_path
    backup_path="${BACKUP_DIR}/spartan_backup_$(date +%Y%m%d%H%M%S)"
    APP_BACKUP_FILE="${backup_path}.tar.gz"
    
    section "Creating backup of ${APP_DIR} at ${APP_BACKUP_FILE}"
    tar -czf "$APP_BACKUP_FILE" -C "$(dirname "$APP_DIR")" --exclude="$(basename "$APP_DIR")/node_modules" "$(basename "$APP_DIR")" || die "Failed to create backup."
    echo "Backup created at: $APP_BACKUP_FILE" | tee -a "$LOG"
}

create_db_backup() {
    if [[ "$DB_ENGINE" == "mysql" ]]; then
        local backup_path="${BACKUP_DIR}/spartan_db_backup_$(date +%Y%m%d%H%M%S)"
        DB_BACKUP_FILE="${backup_path}.sql.gz"
        
        section "Creating database backup at ${DB_BACKUP_FILE}"
        mysqldump -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" | gzip > "$DB_BACKUP_FILE" || die "Failed to create database backup."
        echo "Database backup created at: $DB_BACKUP_FILE" | tee -a "$LOG"
        
    elif [[ "$DB_ENGINE" == "mariadb" ]]; then
        local backup_path="${BACKUP_DIR}/spartan_db_backup_$(date +%Y%m%d%H%M%S)"
        DB_BACKUP_FILE="${backup_path}.sql.gz"
        
        section "Creating database backup at ${DB_BACKUP_FILE}"
        mysqldump -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" | gzip > "$DB_BACKUP_FILE" || die "Failed to create database backup."
        echo "Database backup created at: $DB_BACKUP_FILE" | tee -a "$LOG"
    else
        echo "Database backup skipped: Unsupported DB engine ${DB_ENGINE}" | tee -a "$LOG"
    fi
}

create_backups(){
    mkdir -p "$BACKUP_DIR"
    create_app_backup
    create_db_backup
    create_php_backup
    create_ioncube_backup
}

restore_ioncube_backup() {
    if [[ -n "${IONCUBE_BACKUP_FILE:-}" && -f "$IONCUBE_BACKUP_FILE" ]]; then
        section "Restoring IonCube from ${IONCUBE_BACKUP_FILE}"
        tar -xzf "$IONCUBE_BACKUP_FILE" -C / || die "Failed to restore IonCube backup."
        echo "IonCube backup restored." | tee -a "$LOG"
    else
        echo "No IonCube backup file to restore."
    fi
}

restore_php_backup() {
    if [[ -n "${PHP_BACKUP_FILE:-}" && -f "$PHP_BACKUP_FILE" ]]; then
        section "Restoring IonCube from ${PHP_BACKUP_FILE}"
        tar -xzf "$PHP_BACKUP_FILE" -C / || die "Failed to restore PHP backup."
        echo "PHP backup restored" | tee -a "$LOG"
    else
        echo "No PHP backup file to restore." | tee -a "$LOG"
    fi
}

restore_app_backup() {
    if [[ -n "${APP_BACKUP_FILE}" && -f "$APP_BACKUP_FILE" ]]; then
        section "Restoring backup from ${APP_BACKUP_FILE}"
        find "$APP_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || true
        [[ -d "$APP_DIR" ]] || mkdir -p "$APP_DIR"
        tar -xzf "$APP_BACKUP_FILE" -C "$(dirname "$APP_DIR")" || die "Failed to restore backup."
        echo "Backup restored successfully." | tee -a "$LOG"
    else
        echo "No app backup file found to restore." | tee -a "$LOG"
    fi
}

restore_db_backup() {
    if [[ -n "$DB_BACKUP_FILE" && -f "$DB_BACKUP_FILE" ]]; then
        if [[ "$DB_ENGINE" == "mysql" || "$DB_ENGINE" == "mariadb" ]]; then
            section "Restoring database backup from ${DB_BACKUP_FILE}"
            gunzip < "$DB_BACKUP_FILE" | mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" || die "Failed to restore database backup."
            echo "Database backup restored successfully." | tee -a "$LOG"
        else
            echo "Unsupported database engine: ${DB_ENGINE}" | tee -a "$LOG"
        fi
    else
        echo "No database backup file found to restore." | tee -a "$LOG"
    fi
}

restore_backups() {
    section "Something went wrong! restoring backups..."
    restore_app_backup
    restore_db_backup
    restore_php_backup
    restore_ioncube_backup
    app_restore_steps
    apply_permissions
    app_maintenance_off
    die "Backups restored!"
}

app_get_dir() {
    if [[ ! -d "${APP_DIR}" || -z "$(ls -A -- "$APP_DIR" 2>/dev/null)" ]]; then
        if [[ "$NONINTERACTIVE" == 0 ]]; then
            ask_update_app_dir
        else
            echo "APP directory doesn't exist or is empty."
            exit 1
        fi
    fi
}

app_find_web(){
    if systemctl is-active --quiet nginx 2>/dev/null; then
        WEB="nginx"
    elif systemctl is-active --quiet apache2 2>/dev/null || systemctl is-active --quiet httpd 2>/dev/null; then
        WEB="apache"
    elif [[ -f /etc/nginx/conf.d/dezerx.conf || -f /etc/nginx/sites-available/dezerx.conf ]]; then
        WEB="nginx"
    elif systemctl is-enabled --quiet nginx 2>/dev/null; then
        WEB="nginx"
    elif systemctl cat apache2 >/dev/null 2>&1 || systemctl cat httpd >/dev/null 2>&1; then
        WEB="apache"
    else
        die "No supported web server detected (nginx or apache)."
    fi
}

app_get_var() {
    local envfile="${APP_DIR}/.env"

    get_env_value(){
        local key=$1 
        val=$(grep -E "^${key}=" "$envfile" | head -n 1 | cut -d'=' -f2-)
        val="$(echo "${val}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

        if [[ "${val}" =~ ^\"(.*)\"$ ]]; then
            val="${BASH_REMATCH[1]}"
        elif [[ "${val}" =~ ^\'(.*)\'$ ]]; then
            val="${BASH_REMATCH[1]}"
        fi
        val=$(echo "${val}" | sed -e 's/\\\\/\\/g' -e 's/\\"/"/g')
        echo "${val}"
    }

    if [[ -f "$envfile" ]]; then
        section "Reading existing .env file for configuration"
        DOMAIN=$(get_env_value "APP_URL" | sed 's|http[s]*://||' | sed 's|/.*||')
        APP_KEY=$(get_env_value "APP_KEY")
        DB_CONNECTION=$(get_env_value "DB_CONNECTION")
        DB_HOST=$(get_env_value "DB_HOST")
        DB_PORT=$(get_env_value "DB_PORT")
        DB_NAME=$(get_env_value "DB_DATABASE")
        DB_USER=$(get_env_value "DB_USERNAME")
        DB_PASS=$(get_env_value "DB_PASSWORD")
        
        DB_CONNECTION=${DB_CONNECTION:-mariadb}
        DB_ENGINE=${DB_ENGINE:-mariadb}
        DB_HOST=${DB_HOST:-127.0.0.1}
        DB_PORT=${DB_PORT:-3306}
        DB_NAME=${DB_NAME:-dezerx}
        DB_USER=${DB_USER:-dezer}
        DB_PASS=${DB_PASS:-}

        case "$DB_CONNECTION" in
            mysql) DB_ENGINE="mysql" ;;
            mariadb) DB_ENGINE="mariadb" ;;
            *) DB_ENGINE="mariadb" ;;
        esac
        
        if [[ -z "$DOMAIN" || -z "$DB_ENGINE" || -z "$DB_HOST" || -z "$DB_PORT" || -z "$DB_NAME" || -z "$DB_USER" || -z "$DB_PASS" ]]; then
            die "Missing required configuration. Ensure all variables are properly set."
        fi

        app_find_web

        section "Loaded values from .env: Domain=${DOMAIN}, DB Engine=${DB_ENGINE}, Web Server=${WEB}"
    else
        section "No .env file found. Default values will be used."
    fi
}

merge_env() {
    local old_file="${APP_DIR}/.env"
    local tmpl_file="${APP_DIR}/.env.example"
    local merged_tmp=$(mktemp "${APP_DIR}/.env.merged.XXXXXX")

    declare -A OLD_ENV NEW_ENV MERGED_ENV

    load_env_into_array "$old_file" OLD_ENV
    load_env_into_array "$tmpl_file" NEW_ENV

    section "Merging .env"

    while IFS='=' read -r key _; do
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        key=$(echo "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [[ -n "${OLD_ENV[$key]+_}" ]]; then
            MERGED_ENV["$key"]="${OLD_ENV[$key]}"
        else
            MERGED_ENV["$key"]="${NEW_ENV[$key]}"
        fi
    done < "$tmpl_file"

    {
        for key in $(printf '%s\n' "${!MERGED_ENV[@]}" | LC_ALL=C sort); do
            env_write_value "$key" "${MERGED_ENV[$key]}" "$merged_tmp"
        done
    }

    mv -f "$merged_tmp" "$old_file"
    section ".env merged"
}

app_setup_dir(){
    merge_env
    if [[ -f "${APP_DIR}/modules_statuses.json" ]]; then
        mv -- "${APP_DIR}/modules_statuses.json" "${APP_DIR}/modules_statuses.json.new"
        app_merge_json "${APP_DIR}/modules_statuses.json.old" "${APP_DIR}/modules_statuses.json.new" "${APP_DIR}/modules_statuses.json"
    fi
}

Summary(){
    local summary
    summary=$(cat <<EOF
Summary:
Domain: ${DOMAIN}
App dir: ${APP_DIR}
Web server: ${WEB}
Database engine: ${DB_ENGINE}

DB Host: ${DB_HOST}
DB Port: ${DB_PORT}
DB Name: ${DB_NAME}
DB User: ${DB_USER}
EOF
)
    if [[ "$ASSUME_YES" == 0 ]]; then
        printf '%s\n' "$summary" >&2
        confirm_yes "Proceed with installation (live output)?" || exit 1
    else
        printf '\n%s\n\n' "$summary"
    fi
}

verify_webserver(){
    local webserver="$1"
    case "$webserver" in
        nginx)
            WEB="nginx" ;;
        apache)
            WEB="apache" ;;
        *)
            echo "Unknown/unsupported webserver" >&2
            exit 1
            ;;
    esac
}

verify_database(){
    local db_type="$1"
    case "$db_type" in
        mariadb)
            DB_ENGINE="mariadb" ;;
        mysql)
            DB_ENGINE="mysql" ;;
        *)
            echo "Unknown/unsupported database type" >&2
            exit 1
            ;;
    esac
}

verify_ssl(){
    local ssl_mode="$1"
    case "$ssl_mode" in
        install)
            certbot_choice="install"
            ;;
        later)
            certbot_choice="later"
            ;;
        assume)
            certbot_choice="assume"
            ;;
        *)
            echo "Invalid ssl mode. Please try again."
            exit 1
            ;;
    esac
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --install)
                ACTION="install"
                shift
                ;;
            --update)
                ACTION="update"
                shift
                ;;
            --test)
                ACTION="test"
                shift
                ;;
            --delete|--uninstall)
                ACTION="uninstall"
                shift
                ;;
            --app-dir=*)
                local dir="${1#--app-dir=}"
                if [[ "${dir-}" ]]; then
                    APP_DIR="$dir"
                    USED_APP_DIR=1
                    shift
                else
                    echo "Missing argument for --app-dir=" >&2
                    exit 1
                fi
                ;;
            --app-dir)
                if [[ -n "${2-}" ]]; then
                    APP_DIR="$2"
                    shift 2
                else
                    echo "Missing argument for --app-dir" >&2
                    exit 1
                fi
                ;;
            --domain=*)
                local domain="${1#--domain=}"
                if [[ -n "${domain-}" ]]; then
                    DOMAIN="$domain"
                    shift
                else
                    echo "Missing argument for --domain=" >&2
                    exit 1
                fi
                ;;
            --domain)
                if [[ -n "${2-}" ]]; then
                    DOMAIN="$2"
                    shift 2
                else
                    echo "Missing argument for --domain" >&2
                    exit 1
                fi
                ;;
            --webserver=*)
                local webserver
                webserver="${1#--webserver=}"
                if [[ -n "${webserver-}" ]]; then
                    verify_webserver "$webserver"
                    shift
                else
                    echo "Missing argument for --webserver=" >&2
                    exit 1
                fi
                ;;
            --webserver)
                local webserver
                webserver="$2"
                if [[ -n "${webserver-}" ]]; then
                    verify_webserver "$webserver"
                    shift 2
                else
                    echo "Missing argument for --webserver" >&2
                    exit 1
                fi
                ;;
            --db-type=*)
                local db_type
                db_type="${1#--db-type=}"
                if [[ -n "${db_type-}" ]]; then
                    verify_database "$db_type"
                    shift
                else
                    echo "Missing argument for --db-type=" >&2
                    exit 1
                fi
                ;;
            --db-type)
                local db_type
                db_type="$2"
                if [[ -n "${db_type-}" ]]; then
                    verify_database "$db_type"
                    shift 2
                else
                    echo "Missing argument for --db-type" >&2
                    exit 1
                fi
                ;;
            --ssl-mode)
                local ssl_mode
                ssl_mode="$2"
                if [[ -n "${ssl_mode-}" ]]; then
                    verify_ssl "$ssl_mode"
                    shift 2
                else
                    echo "Missing argument for --ssl-mode" >&2
                    exit 1
                fi
                ;;
            --ssl-mode=*)
                local ssl_mode
                ssl_mode="${1#--ssl-mode=}"
                if [[ -n "${ssl_mode-}" ]]; then
                    verify_ssl "$ssl_mode"
                    shift
                else
                    echo "Missing argument for --ssl-mode=" >&2
                    exit 1
                fi
                ;;
            --non-interactive)
                NONINTERACTIVE=1
                ASSUME_YES=1
                shift
                ;;
            -h|--help)
                SHOW_HELP=1
                shift
                ;;
            *)
                echo "Unknown option: $1" >&2
                exit 1
                ;;
        esac
    done
}

noninteractive_checks(){
    local missing_args required_args
    if [[ "$ACTION" == "install" || "$ACTION" == "test" || -z "$ACTION" ]]; then
        missing_args=()
        required_args=(
            ACTION
            DOMAIN
            WEB
            DB_ENGINE
            certbot_choice
        )

        for arg in "${required_args[@]}"; do
            [[ -z "${!arg:-}" ]] && missing_args+=("$arg")
        done

        if [[ "${#missing_args[@]}" -eq 0 ]]; then
            echo "All required arguments supplied continuing in non-interactive mode."
        else
            echo "Missing arguments for non-interactive mode to continue: ${missing_args[*]}"
            exit 1
        fi
    elif [[ "$ACTION" == "update" ]]; then
        if [[ "$USED_APP_DIR" == 1 ]]; then
            echo "All required arguments supplied continuing in non-interactive mode."
        else
            echo "required arguments supplied continuing in non-interactive mode. (missing optional --app-dir)"
        fi
    else
        echo "non-interactive mode not available for this action at the moment."
        exit 1
    fi
}

show_help(){
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
    -h, --help                  Show this help message and exit
    --install                   Run a fresh installation (interactive)
    --update                    Update an existing installation (non-interactive)
    --delete, --uninstall       Delete the application directory (no DB removal)
    --non-interactive           Hide confirmation and configuration prompts
                                (used for 1 line installs/updates)

    --app-dir=PATH              Sets the application directory (DocumentRoot = PATH/public)
                                You can also use the spaced form:  --app-dir PATH

    --domain=HOSTNAME           Primary domain for the vHost, APP_URL and SSL.
                                You can also use the spaced form:  --domain HOSTNAME

    --webserver=SERVER          Sets the web server to install and configure.
                                Accepted values:  nginx | apache (apache not supported atm)
                                You can also use the spaced form:  --webserver SERVER

    --db-type=ENGINE            Sets the database engine to install and configure.
                                Accepted values:  mariadb | mysql
                                You can also use the spaced form:  --db-type ENGINE

    --ssl-mode=MODE             Sets SSL mode to use.
                                Accepted values:  install | later | assume
                                You can also use the spaced form:  --ssl-mode MODE

It's also recommended to use quotes in case the script can't find the custom setting, example:
    --app-dir "/Path To/My spartan/Install/"
EOF
    exit 0
}

parse_args "$@"

[[ "$SHOW_HELP" == 1 ]] && show_help
[[ "$NONINTERACTIVE" == 1 ]] && noninteractive_checks

need_root
detect_os
pm_update_upgrade 0
install_essentials

echo
hr
echo -e "Installer version ${SCRIPT_VERSION}"
hr
echo

if [[ -z "$ACTION" ]]; then
    main_menu
else
    CHOICE="$ACTION"
fi

if [[ "$CHOICE" == "install" ]]; then
    ask_domain
    ask_app_dir
    choose_webserver
    choose_db_engine
    db_collect

    Summary

    download_and_extract

    install_php_stack
    install_webserver
    no_apache
    install_nodejs_lts
    install_db_engine
    db_create
    install_composer
    prepare_ioncube

    detect_web_user_group
    config_php_fpm
    config_opcache
        config_upload_limits
    app_env_setup
    app_install_steps
    apply_permissions
    setup_cron
    setup_systemd_queue

    configure_nginx_http_only
    if [[ -n "${certbot_choice-}" ]]; then
        echo "Skipping SSL prompt, using provided ssl mode: ${certbot_choice}."
    elif [[ "$ASSUME_YES" == 1 ]]; then
        certbot_choice="install"
        echo "Assuming certbot/ssl mode as install."
    else
        certbot_choice="$(menu_select "Install SSL with Certbot for ${DOMAIN} now?" \
            "install|Run certbot automatically" \
            "later|Skip SSL completely" \
            "assume|Use HTTPS template with self-signed certificates")" || exit 1
    fi

    if [[ "$WEB" == "nginx" ]]; then
        case "$certbot_choice" in
            install)
                install_certbot_pkgs
                run_certbot_webroot
                configure_nginx_ssl
                flip_app_url_to_https
                ;;
            later)
                section "Chose HTTP only."
                ;;
            assume)
                section "Assuming SSL - base config for HTTPS."
                install_certbot_pkgs
                create_self_signed_certs
                configure_nginx_ssl
                flip_app_url_to_https
                ;;
            *)
                section "Unexpected response - skipping SSL setup."
                ;;
        esac
    else
        case "$certbot_choice" in
            install)
                install_certbot_pkgs
                run "Certbot (apache)" certbot --apache -d "${DOMAIN}" || true
                flip_app_url_to_https
                ;;
            later)
                section "User chose to install SSL later (Apache)."
                ;;
            assume)
                section "Assuming SSL template for Apache - enabling SSL vhost"
                install_certbot_pkgs
                flip_app_url_to_https
                ;;
            *)   section "Prompt cancelled - skipping Apache SSL setup."
                ;;
        esac

    fi

    app_maintenance_off

    section "All done!"
    echo
    hr
    echo "Summary:"
    hr
    echo "- Domain:       ${DOMAIN:-}"
    echo "- App Path:     ${APP_DIR:-}"
    echo "- Web server:   ${WEB:-}"
    [[ "${certbot_choice:-}" != "later" && -n "${certbot_choice:-}" ]] && echo "- SSL Path:     /etc/letsencrypt/live/${DOMAIN:-}/"
    php -v | grep -qi ioncube && echo "- ionCube:      enabled" || echo "- ionCube:      not detected"
    echo "- DB:"
    echo "-  Engine:      ${DB_ENGINE:-}"
    echo "-  Connection:  ${DB_USER:-}@${DB_HOST:-}:${DB_PORT:-}/${DB_NAME:-}"
    echo "- Logs:"
    echo "-  Script:      ${LOG:-}"
    echo "-  Spartan:     ${APP_DIR:-}/storage/logs/laravel.log"
    [[ "${WEB:-}" == "nginx" ]] && echo "-  nginx:       /var/log/nginx/error.log" || echo "-  apache:      /var/log/httpd/error.log"
    hr
    echo "Useful Commands:"
    hr
    echo "- Check Services: systemctl status dezerx.service"
    echo "- Check Cron:     crontab -l"
    echo "- Check Logs:     tail -n 50 -f ${APP_DIR:-}/storage/logs/laravel.log"
    hr
    echo

    exit 0
elif [[ "$CHOICE" == "update" ]]; then
    app_maintenance_on
    app_get_dir
    app_get_var
    detect_web_user_group

    if ! create_backups; then
        app_maintenance_off
        die "Couldn't make backups. Aborting"
    fi

    safe_update() {
        update_status=0
        trap 'if [[ $update_status -eq 0 ]]; then restore_backups; fi' EXIT

        download_and_extract

        install_php_stack
        prepare_ioncube
        config_opcache
        config_upload_limits
        app_setup_dir
        app_update_steps
        apply_permissions
        setup_cron
        setup_systemd_queue

        if [[ "$WEB" == "nginx" ]]; then
            restart_php_fpm
            ensure_nginx_running
        elif [[ "$WEB" == "apache" ]]; then
            run "Restart Apache" systemctl restart apache2 || systemctl restart httpd
        else
            echo "Unknown web server, cannot restart." | tee -a "$LOG"
        fi

        app_maintenance_off
        update_status=1

        trap - EXIT

        section "All done!"
        echo
        hr
        echo "Summary:"
        hr
        echo "- Domain:       ${DOMAIN:-}"
        echo "- App Path:     ${APP_DIR:-}"
        echo "- Web server:   ${WEB:-}"
        [[ "${certbot_choice:-}" != "later" && -n "${certbot_choice:-}" ]] && echo "- SSL Path:     /etc/letsencrypt/live/${DOMAIN:-}/"
        php -v | grep -qi ioncube && echo "- ionCube:      enabled" || echo "- ionCube:      not detected"
        echo "- DB:"
        echo "-  Engine:      ${DB_ENGINE:-}"
        echo "-  Connection:  ${DB_USER:-}@${DB_HOST:-}:${DB_PORT:-}/${DB_NAME:-}"
        echo "- Logs:"
        echo "-  Script:      ${LOG:-}"
        echo "-  Spartan:     ${APP_DIR:-}/storage/logs/laravel.log"
        [[ "${WEB:-}" == "nginx" ]] && echo "-  nginx:       /var/log/nginx/error.log" || echo "-  apache:      /var/log/httpd/error.log"
        hr
        echo "Useful Commands:"
        hr
        echo "- Check Services: systemctl status dezerx.service"
        echo "- Check Cron:     crontab -l"
        echo "- Check Logs:     tail -n 50 -f ${APP_DIR:-}/storage/logs/laravel.log"
        hr
        echo
    }
    safe_update
    exit 0
elif [[ "$CHOICE" == "uninstall" ]]; then
    if [[ "$ASSUME_YES" == 0 ]]; then
        echo "Are you sure you want to delete the application at ${APP_DIR}?" >&2
        echo "This will NOT delete the database or any backups you may have created." >&2
        echo "This action cannot be undone." >&2
        confirm_yes "Delete ${APP_DIR} now?" || exit 1
    fi
    if [[ -d "$APP_DIR" ]]; then
        run "Remove application directory ${APP_DIR}" rm -rf "$APP_DIR"
        echo "Application at ${APP_DIR} has been deleted."
        echo "Note: Database and backups are NOT deleted."
        exit 0
    else
        die "Application directory ${APP_DIR} does not exist."
    fi
elif [[ "$CHOICE" == "test" ]]; then
    echo "test :3"

    db_collect

    echo
    hr
    echo "Summary:"
    hr
    echo "- Domain:       ${DOMAIN:-}"
    echo "- App Path:     ${APP_DIR:-}"
    echo "- Web server:   ${WEB:-}"
    [[ "${certbot_choice:-}" != "later" && -n "${certbot_choice:-}" ]] && echo "- SSL Path:     /etc/letsencrypt/live/${DOMAIN:-}/"
    php -v | grep -qi ioncube && echo "- ionCube:      enabled" || echo "- ionCube:      not detected"
    echo "- DB:"
    echo "-  Engine:      ${DB_ENGINE:-}"
    echo "-  Connection:  ${DB_USER:-}@${DB_HOST:-}:${DB_PORT:-}/${DB_NAME:-}"
    echo "- Logs:"
    echo "-  Script:      ${LOG:-}"
    echo "-  Spartan:     ${APP_DIR:-}/storage/logs/laravel.log"
    [[ "${WEB:-}" == "nginx" ]] && echo "-  nginx:       /var/log/nginx/error.log" || echo "-  apache:      /var/log/httpd/error.log"
    hr
    echo "Useful Commands:"
    hr
    echo "- Check Services: systemctl status dezerx.service"
    echo "- Check Cron:     crontab -l"
    echo "- Check Logs:     tail -n 50 -f ${APP_DIR:-}/storage/logs/laravel.log"
    hr
    echo

    exit 0
else
    echo "No valid choice made, exiting."
fi
