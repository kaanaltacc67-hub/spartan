#!/usr/bin/env bash
set -euo pipefail
trap 'echo "[ERR] Installer failed at line ${LINENO}." >&2' ERR

TITLE="DezerX Spartan"
LOG="/var/log/spartan_installer.log"
DOMAIN=""
APP_DIR="/var/www/spartan"
readonly SPARTAN_URL="https://raw.githubusercontent.com/kaanaltacc67-hub/spartan/main/spartan.zip"
ARCHIVE_FILE=""
RELEASE_DIR=""
BACKUP_DIR=""
CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
APP_USER_DEFAULT="www-data"
APP_GROUP_DEFAULT="www-data"
PHP_VER="8.4"

ACTION=""
WEB=""
DB_ENGINE=""
certbot_choice=""
SHOW_HELP=0
NONINTERACTIVE=0
USED_APP_DIR=0
CHECK_ARCHIVE=0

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
            pkgs=(curl apt-transport-https ca-certificates gnupg lsb-release jq python3 rsync tar file openssl procps cron diffutils)
        ;;
        fedora|centos|rhel|almalinux|rocky)
            pkgs=(curl ca-certificates gnupg jq python3 rsync tar file openssl procps cronie diffutils)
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

validate_app_dir(){
    [[ "$APP_DIR" == /* && ! -L "$APP_DIR" ]] || die "Use an absolute application directory, not a symlink."
    APP_DIR=$(realpath -m -- "$APP_DIR")
    [[ "$APP_DIR" != / && "$APP_DIR" =~ ^/[a-zA-Z0-9_./[:blank:]-]+$ ]] || die "Invalid application directory."
    case "$CHOICE" in
        install)
            if [[ -e "$APP_DIR" ]]; then
                [[ -d "$APP_DIR" && -z "$(ls -A -- "$APP_DIR")" ]] || die "Fresh installs require an empty directory. Use --update for an existing installation."
            fi
            ;;
        update|uninstall)
            [[ -f "$APP_DIR/artisan" && -f "$APP_DIR/composer.json" && -f "$APP_DIR/modules_statuses.json" ]] ||
                die "No Spartan installation found in $APP_DIR."
            ;;
    esac
}

app_prepare_dir(){
    validate_app_dir
    run "Ensure application directory exists" mkdir -p -- "$APP_DIR"
    [[ "$CHOICE" == "update" ]] || return 0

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
            "${update_tmpdir}/" || die "Failed to preserve application data before update."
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
            "${APP_DIR}/" || die "Failed to restore application data."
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
    mv -- "${update_tmpdir}/.env" "${APP_DIR}/.env"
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
}

open_terminal(){
    if ! { command exec 3<>/dev/tty; } 2>/dev/null || [[ ! -t 3 ]]; then
        printf '%s\n' 'Etkileşimli terminal bulunamadı. SSH ile bağlanırken -t kullanın veya --non-interactive seçeneklerini belirtin.' >&2
        exit 1
    fi
}

cancel_install(){
    printf '\nİşlem iptal edildi.\n' >&3
    exit 0
}

prompt_value(){
    local field="$1" label="$2" fallback="${3-}" mode="${4-}" answer
    local -a options=(-r -u 3)
    [[ "$mode" == hidden ]] && options+=(-s)
    printf '%s' "$label" >&3
    [[ -z "$fallback" ]] || printf ' [%s]' "$fallback" >&3
    printf ' > ' >&3
    if ! IFS= read "${options[@]}" answer; then
        printf '\nTerminal girişi kapandı. İşlem durduruldu.\n' >&3
        exit 1
    fi
    [[ "$mode" != hidden ]] || printf '\n' >&3
    answer="${answer%$'\r'}"
    printf -v "$field" '%s' "${answer:-$fallback}"
}

choose_number(){
    local field_name="$1" heading="$2" default_number="$3" choice_num item i=1
    shift 3
    printf '\n%s\n' "$heading" >&3
    for item in "$@"; do
        printf '  %d) %s\n' "$i" "$item" >&3
        i=$((i + 1))
    done
    printf '  0) Çıkış\n' >&3
    while :; do
        prompt_value choice_num "Seçiminiz" "$default_number"
        [[ "$choice_num" != 0 ]] || cancel_install
        if [[ "$choice_num" =~ ^[1-9]$ ]] && (( choice_num <= $# )); then
            printf -v "$field_name" '%s' "$choice_num"
            return 0
        fi
        printf 'Lütfen 0 ile %d arasında bir sayı girin.\n' "$#" >&3
    done
}

confirm_action(){
    local decision
    choose_number decision "$1" 2 "Evet, devam et" "Hayır, iptal et"
    [[ "$decision" == 1 ]] || cancel_install
}

main_menu(){
    local selected
    choose_number selected "$TITLE" "" "Yeni kurulum" "Mevcut kurulumu güncelle" "Spartan'ı kaldır"
    case "$selected" in
        1) CHOICE=install ;;
        2) CHOICE=update ;;
        3) CHOICE=uninstall ;;
    esac
}

valid_host(){
    [[ ${#1} -le 253 && "$1" =~ ^[[:alnum:]]([[:alnum:]-]*[[:alnum:]])?(\.[[:alnum:]]([[:alnum:]-]*[[:alnum:]])?)*$ ]]
}

ask_domain(){
    while ! valid_host "$DOMAIN"; do
        if [[ "$NONINTERACTIVE" == 1 ]]; then
            die "Geçersiz alan adı."
        fi
        [[ -z "$DOMAIN" ]] || printf 'Yalnızca alan adını girin. Örnek: panel.example.com\n' >&3
        prompt_value DOMAIN "Alan adı (ör. panel.example.com)"
    done
    CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
}

ask_app_dir(){
    if [[ "$NONINTERACTIVE" == 0 && "$USED_APP_DIR" == 0 ]]; then
        prompt_value APP_DIR "Spartan dizini" "$APP_DIR"
    fi
    validate_app_dir
}

choose_db_engine(){
    local selected
    if [[ -z "$DB_ENGINE" ]]; then
        choose_number selected "Veritabanı sunucusu" 1 "MariaDB" "MySQL"
        case "$selected" in
            1) DB_ENGINE=mariadb ;;
            2) DB_ENGINE=mysql ;;
        esac
    fi
}

choose_ssl(){
    local selected
    if [[ -z "$certbot_choice" ]]; then
        choose_number selected "SSL ayarı" 1 "Let's Encrypt ile HTTPS kur" "Şimdilik HTTP kullan" "Kendinden imzalı sertifika oluştur"
        case "$selected" in
            1) certbot_choice=install ;;
            2) certbot_choice=later ;;
            3) certbot_choice=assume ;;
        esac
    fi
}

DB_HOST="127.0.0.1"; DB_PORT="3306"; DB_NAME="dezerx"; DB_USER="dezer"; DB_PASS=""
db_collect(){
    local repeated
    [[ "$NONINTERACTIVE" == 0 ]] || return 0
    printf '\nEnter ile köşeli parantezdeki değeri kullanabilirsiniz.\n' >&3
    while :; do
        prompt_value DB_HOST "Veritabanı adresi" "127.0.0.1"
        if valid_host "$DB_HOST" || [[ "$DB_HOST" =~ ^[[:xdigit:]:]+:[[:xdigit:]:]+$ ]]; then break; fi
        printf 'Geçerli bir sunucu adı veya IP adresi girin.\n' >&3
    done
    while :; do
        prompt_value DB_PORT "Bağlantı noktası" "3306"
        if [[ "$DB_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( DB_PORT <= 65535 )); then break; fi
        printf '1 ile 65535 arasında bir sayı girin.\n' >&3
    done
    while :; do
        prompt_value DB_NAME "Veritabanı adı" "dezerx"
        [[ "$DB_NAME" =~ ^[a-zA-Z0-9_-]+$ ]] && break
        printf 'Harf, rakam, tire veya alt çizgi kullanın.\n' >&3
    done
    while :; do
        prompt_value DB_USER "Veritabanı kullanıcısı" "dezer"
        [[ "$DB_USER" =~ ^[a-zA-Z0-9_.-]+$ ]] && break
        printf 'Harf, rakam, nokta, tire veya alt çizgi kullanın.\n' >&3
    done
    while :; do
        prompt_value DB_PASS "Veritabanı parolası (otomatik oluşturmak için Enter)" "" hidden
        [[ -n "$DB_PASS" ]] || break
        prompt_value repeated "Parolayı tekrar girin" "" hidden
        [[ "$DB_PASS" == "$repeated" ]] && break
        printf 'Parolalar eşleşmiyor. Tekrar deneyin.\n' >&3
    done
}

mysql_exec(){
    local SQL="$1" ROOTPW
    if mysql --protocol=socket -uroot -e "SELECT 1;" >/dev/null 2>&1; then
        mysql --protocol=socket -uroot <<< "$SQL"
    elif mysql -uroot -e "SELECT 1;" >/dev/null 2>&1; then
        mysql -uroot <<< "$SQL"
    else
        if [[ "$NONINTERACTIVE" == 1 ]]; then
            printf 'Veritabanı yöneticisi için parolasız yerel oturum açılamadı.\n' >&2
            return 1
        fi
        prompt_value ROOTPW "MySQL/MariaDB root parolası" "" hidden
        MYSQL_PWD="$ROOTPW" mysql -uroot <<< "$SQL"
    fi
}

db_create(){
    if [[ -z "$DB_PASS" ]]; then
        DB_PASS=$(openssl rand -hex 16)
        echo "Otomatik oluşturulan veritabanı parolası .env dosyasına kaydedilecek."
    fi
    local SQL_PASS="${DB_PASS//\\/\\\\}"
    SQL_PASS="${SQL_PASS//\'/\\\'}"
    local SQL="
    CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
    CREATE USER IF NOT EXISTS '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${SQL_PASS}';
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
                run "Adding nginx signing key" bash -o pipefail -c 'curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor > /usr/share/keyrings/nginx-archive-keyring.gpg' 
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
                run "Installing yum-utils" yum -y install yum-utils
                
                run "Creating /etc/yum.repos.d/nginx.repo" bash -lc " cat > '/etc/yum.repos.d/nginx.repo' <<'EOF'
[nginx-stable]
name=nginx stable repo
baseurl=http://nginx.org/packages/centos/\$releasever/\$basearch/
gpgcheck=1
enabled=1
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true

[nginx-mainline]
name=nginx mainline repo
baseurl=http://nginx.org/packages/mainline/centos/\$releasever/\$basearch/
gpgcheck=1
enabled=0
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true
EOF"
                run "Enabling nginx mainline packages" yum-config-manager --enable nginx-mainline
                run "Installing nginx" yum -y install nginx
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

cleanup_release(){
    if [[ -n "$RELEASE_DIR" && -d "$RELEASE_DIR" ]]; then
        rm -rf -- "$RELEASE_DIR"
    fi
    RELEASE_DIR=""
}

stage_release(){
    local archive
    RELEASE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/spartan-release.XXXXXXXX")
    trap cleanup_release EXIT
    archive="$RELEASE_DIR/spartan.zip"

    if [[ -n "$ARCHIVE_FILE" ]]; then
        [[ -f "$ARCHIVE_FILE" && -r "$ARCHIVE_FILE" ]] || die "Cannot open local ZIP: $ARCHIVE_FILE"
        section "Using local Spartan ZIP: $ARCHIVE_FILE"
        cp -- "$ARCHIVE_FILE" "$archive"
    else
        section "Downloading Spartan from $SPARTAN_URL"
        curl -q --fail --show-error --silent --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 15 --max-time 300 --retry 2 --output "$archive" "$SPARTAN_URL" ||
            die "Download failed. Confirm the GitHub file is publicly readable or use --archive /path/to/spartan.zip."
    fi

    section "Validating and extracting the Spartan ZIP"
    python3 -I - "$archive" "$RELEASE_DIR/app" <<'PYTHON'
import json
from pathlib import Path
import stat
import sys
import zipfile

archive, dest = map(Path, sys.argv[1:])
try:
    with zipfile.ZipFile(archive) as z:
        names = set()
        for item in z.infolist():
            name = item.filename
            parts = name.rstrip("/").split("/")
            kind = stat.S_IFMT(item.external_attr >> 16)
            if ("\\" in name or ":" in name or any(p in ("", ".", "..") for p in parts)
                    or kind not in (0, stat.S_IFREG, stat.S_IFDIR)
                    or item.flag_bits & 1 or name in names):
                raise ValueError("Invalid archive entry: " + repr(name))
            names.add(name)

        roots = {n.split("/", 1)[0] for n in names}
        prefix = next(iter(roots)) + "/" if len(roots) == 1 else ""
        required = ("artisan", "composer.json", "bootstrap/app.php", "public/index.php",
                    ".env.example", "package.json", "modules_statuses.json")
        for name in required:
            if prefix + name not in names:
                raise ValueError("Missing Spartan file: " + name)
        if prefix + ".env" in names:
            raise ValueError("The release ZIP must not contain a configured .env file.")
        for name in ("composer.json", "package.json", "modules_statuses.json"):
            if not isinstance(json.loads(z.read(prefix + name)), dict):
                raise ValueError("Invalid JSON object: " + name)

        z.extractall(dest.parent / "unpacked")
        (dest.parent / "unpacked" / prefix).rename(dest)
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as exc:
    sys.exit("Invalid Spartan ZIP: " + str(exc))
PYTHON
    section "Spartan ZIP verified"
}

deploy_release(){
    [[ -f "$RELEASE_DIR/app/artisan" && -f "$RELEASE_DIR/app/composer.json" ]] ||
        die "No verified release is available."
    app_prepare_dir
    section "Sync application to $APP_DIR"
    rsync -aI -- "$RELEASE_DIR/app/" "$APP_DIR/"
    if [[ "$CHOICE" == "update" ]]; then
        app_restore_files
    fi
    cleanup_release
    echo "App synced to $APP_DIR"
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

configure_nginx_http_only(){
    local sock; sock="$(php_fpm_socket)"
    nginx_layout_detect
    nginx_remove_defaults
    
  run "Write NGINX HTTP-only vHost for ${DOMAIN}" bash -lc "cat >'$NGINX_CONF_PATH' <<'EOF'
server {
    listen 80;
    server_name ${DOMAIN};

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
    run "Test nginx configuration" nginx -t || true
    run "Enable/start nginx" systemctl enable --now nginx
    run "Restart nginx" systemctl restart nginx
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
    [[ "$NGINX_MODE" == "debian" ]] && run "Enable site (symlink)" nginx_enable_site
    start_php_fpm
    run "Test nginx configuration" nginx -t || true
    run "Restart nginx" systemctl restart nginx || true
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
    if [[ ! -f "${APP_DIR}/.env" && -f "${APP_DIR}/.env.example" ]]; then
        run "Copy .env.example -> .env" cp "${APP_DIR}/.env.example" "${APP_DIR}/.env"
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
    run "Restrict .env access" chmod 640 "${APP_DIR}/.env"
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
    BACKUP_DIR=$(mktemp -d /tmp/spartan-backup.XXXXXXXX)
    create_app_backup
    create_db_backup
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
    app_restore_steps
    apply_permissions
    app_maintenance_off
    die "Backups restored!"
}

app_find_web(){
    if systemctl is-active --quiet nginx 2>/dev/null; then
        WEB="nginx"
    elif systemctl is-active --quiet apache2 2>/dev/null || systemctl is-active --quiet httpd 2>/dev/null; then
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
        die "Missing .env file for the existing installation."
    fi
}

merge_env() {
    local old_file="$APP_DIR/.env" tmpl_file="$APP_DIR/.env.example" merged_tmp
    merged_tmp=$(mktemp "$APP_DIR/.env.merged.XXXXXX")
    section "Preserving .env and adding missing application defaults"
    awk -F= '
        NR == FNR {
            print
            key = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            seen[key] = 1
            next
        }
        /^[A-Za-z_][A-Za-z0-9_]*=/ && !($1 in seen) { print }
    ' "$old_file" "$tmpl_file" > "$merged_tmp"
    mv -f -- "$merged_tmp" "$old_file"
}
app_setup_dir(){
    merge_env
    if [[ -f "${APP_DIR}/modules_statuses.json" ]]; then
        mv -- "${APP_DIR}/modules_statuses.json" "${APP_DIR}/modules_statuses.json.new"
        app_merge_json "${APP_DIR}/modules_statuses.json.old" "${APP_DIR}/modules_statuses.json.new" "${APP_DIR}/modules_statuses.json"
    fi
}

show_plan(){
    local ssl_label
    case "$certbot_choice" in
        install) ssl_label="Let's Encrypt" ;;
        later) ssl_label="HTTP" ;;
        assume) ssl_label="Kendinden imzalı sertifika" ;;
    esac
    printf '\nKurulum özeti\n'
    printf '  Alan adı      %s\n  Dizin         %s\n' "$DOMAIN" "$APP_DIR"
    printf '  Web sunucusu  %s\n  SSL           %s\n' "$WEB" "$ssl_label"
    printf '  Veritabanı    %s (%s@%s:%s/%s)\n' "$DB_ENGINE" "$DB_USER" "$DB_HOST" "$DB_PORT" "$DB_NAME"
    printf '  Kaynak        %s\n' "${ARCHIVE_FILE:-$SPARTAN_URL}"
    if [[ "$NONINTERACTIVE" == 0 ]]; then
        confirm_action "Sistem paketleri güncellenecek ve Spartan kurulacak. Devam edilsin mi?"
    fi
}

collect_options(){
    if [[ "$NONINTERACTIVE" == 0 ]]; then
        open_terminal
    fi
    if [[ -z "$ACTION" ]]; then
        main_menu
    else
        CHOICE="$ACTION"
    fi

    case "$CHOICE" in
        install)
            ask_domain
            ask_app_dir
            WEB="${WEB:-nginx}"
            [[ "$WEB" == nginx ]] || die "Yeni kurulumda yalnızca Nginx destekleniyor."
            choose_db_engine
            db_collect
            choose_ssl
            show_plan
            ;;
        update)
            ask_app_dir
            [[ -f "$APP_DIR/.env" ]] || die "Spartan dizininde .env bulunamadı."
            if [[ "$NONINTERACTIVE" == 0 ]]; then
                confirm_action "Sistem paketleri ve $APP_DIR içindeki Spartan kurulumu güncellensin mi?"
            fi
            ;;
        uninstall)
            ask_app_dir
            printf '\nDizin ve içindeki tüm dosyalar kalıcı olarak silinecek. Veritabanı ve harici yedekler korunacak.\n' >&3
            confirm_action "$APP_DIR silinsin mi?"
            ;;
        test) db_collect ;;
    esac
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
                    USED_APP_DIR=1
                    shift 2
                else
                    echo "Missing argument for --app-dir" >&2
                    exit 1
                fi
                ;;
            --archive=*)
                ARCHIVE_FILE="${1#--archive=}"
                [[ -n "$ARCHIVE_FILE" ]] || die "Missing file for --archive"
                shift
                ;;
            --archive)
                [[ -n "${2:-}" && "$2" != --* ]] || die "Missing file for --archive"
                ARCHIVE_FILE="$2"
                shift 2
                ;;
            --check-archive)
                CHECK_ARCHIVE=1
                shift
                ;;
            --domain=*)
                local domain="${1#--domain=}"
                if [[ "${domain-}" ]]; then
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
                shift
                ;;
            -h|--help)
                SHOW_HELP=1
                shift
                ;;
            *)
                die "Unknown option: ${1%%=*}. See --help."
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
    --install                   Install into a new or empty directory
    --update                    Update an existing installation
    --delete, --uninstall       Delete the application directory (no DB removal)
    --non-interactive           Run without terminal prompts (install or update)

    --app-dir=PATH              Sets the application directory (DocumentRoot = PATH/public)
                                You can also use the spaced form:  --app-dir PATH

    --archive PATH              Use a local Spartan ZIP instead of GitHub.
    --check-archive             Validate the ZIP without installing anything.
                                Requires Python 3 and, for downloads, curl.
    Default package: $SPARTAN_URL

    --domain=HOSTNAME           Primary domain for the vHost, APP_URL and SSL.
                                You can also use the spaced form:  --domain HOSTNAME

    --webserver=SERVER          Sets the web server to install and configure.
                                Supported value: nginx
                                You can also use the spaced form:  --webserver SERVER

    --db-type=ENGINE            Sets the database engine to install and configure.
                                Accepted values:  mariadb | mysql
                                You can also use the spaced form:  --db-type ENGINE

    --ssl-mode=MODE             Sets SSL mode to use.
                                Accepted values:  install | later | assume
                                You can also use the spaced form:  --ssl-mode MODE

Examples:
    bash spartan_installer.sh --check-archive
    sudo bash spartan_installer.sh --install --archive ./spartan.zip
    sudo bash spartan_installer.sh --update --app-dir /var/www/spartan
EOF
    exit 0
}

main(){
    parse_args "$@"

    [[ "$SHOW_HELP" == 1 ]] && show_help
    if [[ "$CHECK_ARCHIVE" == 1 ]]; then
        have python3 || die "Python 3 is required to validate the archive."
        [[ -n "$ARCHIVE_FILE" ]] || have curl || die "curl is required for downloading."
        stage_release
        exit 0
    fi
    [[ "$NONINTERACTIVE" == 1 ]] && noninteractive_checks

    need_root
    collect_options

    mkdir -p "$(dirname "$LOG")"
    touch "$LOG"
    chmod 600 "$LOG"
    exec > >(tee -a "$LOG") 2>&1
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
    detect_os
    if [[ "$CHOICE" == "install" || "$CHOICE" == "update" ]]; then
        if ! have python3 || { [[ -z "$ARCHIVE_FILE" ]] && ! have curl; }; then
            case "$DISTRO_ID" in debian|ubuntu) apt-get update ;; esac
            pm_install python3 curl ca-certificates
        fi
        stage_release
        pm_update_upgrade 0
        install_essentials
    fi

    if [[ "$CHOICE" == "install" ]]; then
        deploy_release

        install_php_stack
        install_webserver
        no_apache
        install_nodejs_lts
        install_db_engine
        db_create
        install_composer

        detect_web_user_group
        config_php_fpm
        config_opcache
        app_env_setup
        app_install_steps
        apply_permissions
        setup_cron
        setup_systemd_queue

        configure_nginx_http_only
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
                    section "Assuming SSL – base config for HTTPS."
                    install_certbot_pkgs
                    create_self_signed_certs
                    configure_nginx_ssl
                    flip_app_url_to_https
                    ;;
                *)
                    section "unexpected response – skipping SSL setup."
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
                    section "Assuming SSL template for Apache – enabling SSL vhost"
                    install_certbot_pkgs
                    flip_app_url_to_https
                    ;;
                *)   section "SSL setup skipped."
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
        validate_app_dir
        app_get_var
        detect_web_user_group

        create_backups
        safe_update() {
            update_status=0
            trap 'cleanup_release; if [[ $update_status -eq 0 ]]; then restore_backups; fi' EXIT
            app_maintenance_on
            deploy_release
            install_php_stack
            config_opcache

            app_setup_dir
            app_update_steps
            apply_permissions
            setup_cron
            setup_systemd_queue

            if [[ "$WEB" == "nginx" ]]; then
                restart_php_fpm
                run "Restart nginx" systemctl restart nginx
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
        validate_app_dir
        if [[ -d "$APP_DIR" ]]; then
            run "Remove application directory ${APP_DIR}" rm -rf "$APP_DIR"
            echo "Application at ${APP_DIR} has been deleted."
            echo "Note: Database and backups are NOT deleted."
            exit 0
        else
            die "Application directory ${APP_DIR} does not exist."
        fi
    elif [[ "$CHOICE" == "test" ]]; then
        echo "Ayarlar kontrol edildi."
        echo
        hr
        echo "Summary:"
        hr
        echo "- Domain:       ${DOMAIN:-}"
        echo "- App Path:     ${APP_DIR:-}"
        echo "- Web server:   ${WEB:-}"
        [[ "${certbot_choice:-}" != "later" && -n "${certbot_choice:-}" ]] && echo "- SSL Path:     /etc/letsencrypt/live/${DOMAIN:-}/"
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
}

main "$@" </dev/null
