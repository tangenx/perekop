#!/bin/sh
# shellcheck shell=dash

REPO="https://api.github.com/repos/tangenx/perekop/releases/latest"
COUNT=3
XRAY_LATEST=0
[ "$1" = "--xray-latest" ] && XRAY_LATEST=1

# Cached flag to switch between ipk or apk package managers
PKG_IS_APK=0
command -v apk >/dev/null 2>&1 && PKG_IS_APK=1

umask 077
DOWNLOAD_DIR=$(mktemp -d /tmp/perekop-install.XXXXXX) || {
    printf "\033[31;1m%s\033[0m\n" "Failed to create temporary directory" >&2
    exit 1
}
trap 'rm -rf "$DOWNLOAD_DIR" /tmp/xray-latest.zip /tmp/xray-latest.* /tmp/perekop-release.json /tmp/perekop-release.SHA256SUMS 2>/dev/null' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

msg() {
    printf "\033[32;1m%s\033[0m\n" "$1"
}

pkg_is_installed () {
    local pkg_name="$1"

    if [ "$PKG_IS_APK" -eq 1 ]; then
        # grep -q should work without change based on example from documentation
        # apk list --installed --providers dnsmasq
        # <dnsmasq> dnsmasq-full-2.90-r3 x86_64 {feeds/base/package/network/services/dnsmasq} (GPL-2.0) [installed]
        apk list --installed | grep -q "$pkg_name"
    else
        opkg list-installed | grep -q "$pkg_name"
    fi
}

pkg_remove() {
    local pkg_name="$1"

    if [ "$PKG_IS_APK" -eq 1 ]; then
        # TODO: check --force-depends flag
        # Nothing here: https://openwrt.org/docs/guide-user/additional-software/opkg-to-apk-cheatsheet
        apk del "$pkg_name"
    else
        opkg remove --force-depends "$pkg_name"
    fi
}

# opkg/apk do not expand wildcards, so enumerate installed names by prefix
pkg_remove_prefix() {
    local prefix="$1" pkg pkg_names

    if [ "$PKG_IS_APK" -eq 1 ]; then
        pkg_names=$(apk info 2>/dev/null | grep "^$prefix")
    else
        pkg_names=$(opkg list-installed 2>/dev/null | awk -v p="$prefix" 'index($1, p) == 1 {print $1}')
    fi
    for pkg in $pkg_names; do
        pkg_remove "$pkg"
    done
}

pkg_list_update() {
    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk update
    else
        opkg update
    fi
}

pkg_install() {
    local pkg_file="$1"

    if [ "$PKG_IS_APK" -eq 1 ]; then
        # Can't install without flag based on info from documentation
        # If you're installing a non-standard (self-built) package, use the --allow-untrusted option:
        apk add --allow-untrusted "$pkg_file"
    else
        opkg install "$pkg_file"
    fi
}

XRAY_REQUIRED_VERSION="25.1.30"
XRAY_HYSTERIA_MIN_VERSION="26.1.13"

is_min_package_version() {
    local current="$1"
    local required="$2"

    awk -v current="$current" -v required="$required" '
        BEGIN {
            split(current, current_parts, ".")
            split(required, required_parts, ".")
            for (i = 1; i <= 3; i++) {
                if (current_parts[i] + 0 > required_parts[i] + 0) exit 0
                if (current_parts[i] + 0 < required_parts[i] + 0) exit 1
            }
            exit 0
        }'
}

xray_get_version() {
    xray version 2>/dev/null | head -n 1 | awk '{print $2}'
}

xray_repo_version() {
    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk search -e xray-core 2>/dev/null | head -n 1 | awk '{print $1}' | sed 's/^xray-core-//; s/-r[0-9][0-9]*$//'
    else
        opkg list xray-core 2>/dev/null | awk '/^xray-core - / {print $3; exit}' | sed 's/-[0-9][0-9]*$//'
    fi
}

xray_install_from_repo() {
    msg "Installing/upgrading xray-core from the OpenWrt package repository..."
    pkg_list_update
    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk add --upgrade xray-core 2>/dev/null || apk add xray-core
    else
        opkg install xray-core 2>/dev/null || opkg upgrade xray-core
    fi
}

xray_install_latest_xtls() {
    local arch asset url tmpdir
    if [ "$PKG_IS_APK" -eq 1 ]; then
        arch=$(apk --print-arch 2>/dev/null | head -n 1)
    else
        arch=$(opkg print-architecture 2>/dev/null | awk '!/all|noarch/ {print $2; exit}')
    fi
    case "$arch" in
        x86_64*|amd64*) asset="Xray-linux-64.zip" ;;
        aarch64*|arm64*) asset="Xray-linux-arm64-v8a.zip" ;;
        arm_cortex-a7*|arm_cortex-a9*|arm_cortex-a15*|armv7*|armv8*) asset="Xray-linux-arm32-v7a.zip" ;;
        arm_cortex-a5*|armv5*) asset="Xray-linux-arm32-v5.zip" ;;
        i386*|i686*) asset="Xray-linux-32.zip" ;;
        mips_24kc|mipsel_24kc) asset="" ;;
        *) asset="" ;;
    esac

    if [ -z "$asset" ]; then
        msg "No official XTLS Xray binary for architecture '$arch'. Keeping the repository xray-core package."
        return 0
    fi

    if ! command -v unzip >/dev/null 2>&1; then
        msg "unzip is required to install the Xray binary. Installing it..."
        pkg_list_update && pkg_install unzip || { msg "Cannot install unzip; keeping repository xray-core."; return 0; }
    fi

    url=$(wget -qO- https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null | grep -o "https:[^\" ]*/$asset" | head -n 1)
    [ -n "$url" ] || { msg "Could not find $asset in XTLS releases; keeping repository xray-core."; return 0; }

    msg "Downloading latest Xray ($asset)..."
    wget -qO /tmp/xray-latest.zip "$url" || { msg "Xray download failed; keeping repository xray-core."; return 0; }
    local dgst_url expected_sha actual_sha
    dgst_url=$(wget -qO- https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null | grep -o "https:[^\" ]*/${asset}\\.dgst" | head -n 1)
    if [ -n "$dgst_url" ] && command -v sha256sum >/dev/null 2>&1; then
        wget -qO /tmp/xray-latest.zip.dgst "$dgst_url" 2>/dev/null || true
        expected_sha=$(sed -n 's/^SHA2-256=[[:space:]]*//p' /tmp/xray-latest.zip.dgst 2>/dev/null | tr -d ' \r' | tr 'A-F' 'a-f' | head -n 1)
        if [ -n "$expected_sha" ]; then
            actual_sha=$(sha256sum /tmp/xray-latest.zip 2>/dev/null | awk '{print $1}' | tr 'A-F' 'a-f')
            if [ "$actual_sha" != "$expected_sha" ]; then
                rm -f /tmp/xray-latest.zip /tmp/xray-latest.zip.dgst
                msg "Xray checksum verification failed; keeping repository xray-core."
                return 0
            fi
            msg "Xray checksum verified (SHA256)."
        else
            msg "Xray checksum file found but SHA256 could not be parsed; continuing without verification."
        fi
        rm -f /tmp/xray-latest.zip.dgst
    elif [ -z "$dgst_url" ]; then
        msg "No Xray checksum asset found for $asset; continuing without verification."
    fi
    tmpdir=$(mktemp -d /tmp/xray-latest.XXXXXX)
    unzip -qo /tmp/xray-latest.zip -d "$tmpdir" || { rm -rf "$tmpdir" /tmp/xray-latest.zip; msg "Xray archive extraction failed; keeping repository xray-core."; return 0; }
    [ -f "$tmpdir/xray" ] || { rm -rf "$tmpdir" /tmp/xray-latest.zip; msg "Xray archive has no binary; keeping repository xray-core."; return 0; }
    chmod +x "$tmpdir/xray" 2>/dev/null
    if ! "$tmpdir/xray" version >/dev/null 2>&1; then
        rm -rf "$tmpdir" /tmp/xray-latest.zip
        msg "Downloaded Xray binary does not run on this router; keeping repository xray-core."
        return 0
    fi
    if [ -e /usr/bin/xray ]; then
        cp /usr/bin/xray /usr/bin/xray.opkg.bak 2>/dev/null || true
    fi
    # Unlink first: overwriting a running binary fails with ETXTBSY
    if rm -f /usr/bin/xray && cp "$tmpdir/xray" /usr/bin/xray && chmod 755 /usr/bin/xray; then
        rm -rf "$tmpdir" /tmp/xray-latest.zip
        if [ -x /etc/init.d/xray ] && /etc/init.d/xray status >/dev/null 2>&1; then
            /etc/init.d/xray restart
        fi
        msg "Latest Xray installed. Package upgrades may overwrite /usr/bin/xray — run install.sh --xray-latest again if needed."
    else
        rm -rf "$tmpdir" /tmp/xray-latest.zip
        if [ -e /usr/bin/xray.opkg.bak ]; then
            cp /usr/bin/xray.opkg.bak /usr/bin/xray 2>/dev/null && chmod 755 /usr/bin/xray
        fi
        msg "Failed to replace /usr/bin/xray; the previous binary was restored."
    fi
}

update_config() {
    printf "\033[48;5;196m\033[1m╔══════════════════════════════════════════════════════════════════════╗\033[0m\n"
    printf "\033[48;5;196m\033[1m║ ! Обнаружена старая версия perekop.                                   ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Если продолжите обновление, вам потребуется настроить Perekop заново. ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Старая конфигурация будет сохранена в /etc/config/perekop-070         ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Подробности: https://github.com/tangenx/perekop                     ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Точно хотите продолжить?                                             ║\033[0m\n"
    printf "\033[48;5;196m\033[1m╚══════════════════════════════════════════════════════════════════════╝\033[0m\n"

    echo ""

    printf "\033[48;5;196m\033[1m╔══════════════════════════════════════════════════════════════════════╗\033[0m\n"
    printf "\033[48;5;196m\033[1m║ ! Detected old perekop version.                                       ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ If you continue the update, you will need to RECONFIGURE perekop.     ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Your old configuration will be saved to /etc/config/perekop-070       ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Details: https://github.com/tangenx/perekop                         ║\033[0m\n"
    printf "\033[48;5;196m\033[1m║ Are you sure you want to continue?                                   ║\033[0m\n"
    printf "\033[48;5;196m\033[1m╚══════════════════════════════════════════════════════════════════════╝\033[0m\n"

    msg "Continue? (yes/no)"

    while true; do
            read -r -p '' CONFIG_UPDATE || { msg "Non-interactive input; aborting without resetting the config."; exit 1; }
            case $CONFIG_UPDATE in

            yes|y|Y)
                local config_ref config_url release_json
                config_ref="main"
                release_json=$(wget -qO- "$REPO" 2>/dev/null)
                if [ -n "$release_json" ]; then
                    config_ref=$(printf '%s' "$release_json" | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"tag_name"[[:space:]]*:[[:space:]]*"//; s/"$//')
                    [ -n "$config_ref" ] || config_ref="main"
                fi
                config_url="https://raw.githubusercontent.com/tangenx/perekop/${config_ref}/perekop/files/etc/config/perekop"
                mv /etc/config/perekop /etc/config/perekop-070
                if wget -qO /etc/config/perekop "$config_url"; then
                    msg "Perekop config has been reset to default (ref: $config_ref). Your old config saved in /etc/config/perekop-070"
                else
                    msg "Failed to download default config for $config_ref; trying main..."
                    if wget -qO /etc/config/perekop "https://raw.githubusercontent.com/tangenx/perekop/refs/heads/main/perekop/files/etc/config/perekop"; then
                        msg "Perekop config has been reset from main. Your old config saved in /etc/config/perekop-070"
                    else
                        msg "Failed to download default config. Restoring your previous config."
                        mv /etc/config/perekop-070 /etc/config/perekop
                        exit 1
                    fi
                fi
                break
                ;;
            *)
                msg "Exit"
                exit 1
                ;;
        esac
    done
}

main() {
    check_system

    if command -v timeout >/dev/null 2>&1; then
        timeout 15 /usr/sbin/ntpd -q -p 194.190.168.1 -p 216.239.35.0 -p 216.239.35.4 -p 162.159.200.1 -p 162.159.200.123 >/dev/null 2>&1 || msg "Time sync skipped or timed out; continuing."
    else
        /usr/sbin/ntpd -q -p 194.190.168.1 -p 216.239.35.0 -p 216.239.35.4 -p 162.159.200.1 -p 162.159.200.123 >/dev/null 2>&1 &
        sleep 5
    fi

    pkg_list_update || { echo "Packages list update failed"; exit 1; }

    # Ask about the latest Xray before installing perekop, so the user
    # is not surprised by a stock Xray being installed first
    xray_core
    xray_latest

    if [ -f "/etc/init.d/perekop" ]; then
        msg "Perekop is already installed. Upgrading..."
    else
        msg "Installing perekop..."
    fi

    local release_json="/tmp/perekop-release.json"
    local checksum_file="/tmp/perekop-release.SHA256SUMS"
    rm -f "$release_json" "$checksum_file"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "https://api.github.com/repos/tangenx/perekop/releases/latest" -o "$release_json" 2>/dev/null || true
    fi
    if [ ! -s "$release_json" ]; then
        wget -qO "$release_json" "$REPO" 2>/dev/null || true
    fi
    if [ -s "$release_json" ] && grep -q 'API rate limit ' "$release_json" 2>/dev/null; then
        msg "You've reached the GitHub rate limit. Repeat in five minutes."
        rm -f "$release_json"
        exit 1
    fi

    local grep_url_pattern checksum_url
    if [ "$PKG_IS_APK" -eq 1 ]; then
        grep_url_pattern='https://[^"[:space:]]*\.apk'
    else
        grep_url_pattern='https://[^"[:space:]]*\.ipk'
    fi

    if [ -s "$release_json" ]; then
        checksum_url=$(grep -o 'https://[^"[:space:]]*\(SHA256SUMS\(\.txt\)\?\|checksums[^"[:space:]]*\.sha256\|[^"[:space:]]*\.sha256sums\?\)' "$release_json" 2>/dev/null | head -n 1)
        if [ -n "$checksum_url" ] && command -v sha256sum >/dev/null 2>&1; then
            if wget -qO "$checksum_file" "$checksum_url" 2>/dev/null && [ -s "$checksum_file" ]; then
                msg "Downloaded release checksum file; package integrity will be verified when entries match."
            else
                rm -f "$checksum_file"
            fi
        fi
    fi

    # Kept out of a pipeline so failures can abort the whole install
    if [ -s "$release_json" ]; then
        grep -o "$grep_url_pattern" "$release_json"
    else
        wget -qO- "$REPO" 2>/dev/null | grep -o "$grep_url_pattern"
    fi > "$DOWNLOAD_DIR/.urls"

    while read -r url; do
        [ -n "$url" ] || continue
        filename=$(basename "$url")
        filepath="$DOWNLOAD_DIR/$filename"

        attempt=0
        while [ $attempt -lt $COUNT ]; do
            msg "Download $filename (count $((attempt+1)))..."
            if wget -q -O "$filepath" "$url"; then
                if [ -s "$filepath" ]; then
                    if [ -s "$checksum_file" ] && command -v sha256sum >/dev/null 2>&1; then
                        expected_sha=$(awk -v f="$filename" '$2==f || $2=="*"f || $2=="./"f {print $1; exit}' "$checksum_file" 2>/dev/null | tr 'A-F' 'a-f')
                        if [ -z "$expected_sha" ]; then
                            msg "No checksum entry for $filename in the release SHA256SUMS. Aborting: cannot verify package integrity."
                            rm -f "$filepath"
                            exit 1
                        fi
                        actual_sha=$(sha256sum "$filepath" 2>/dev/null | awk '{print $1}' | tr 'A-F' 'a-f')
                        if [ "$actual_sha" != "$expected_sha" ]; then
                            msg "Checksum verification failed for $filename"
                            rm -f "$filepath"
                            attempt=$((attempt+1))
                            continue
                        fi
                        msg "$filename checksum verified"
                    else
                        msg "No release SHA256SUMS available; $filename is installed WITHOUT integrity verification."
                    fi
                    msg "$filename successfully downloaded"
                    break
                fi
            fi
            msg "Download error for $filename. Retrying..."
            rm -f "$filepath"
            attempt=$((attempt+1))
        done

        if [ $attempt -eq $COUNT ]; then
            msg "Failed to download $filename after $COUNT attempts"
        fi
    done < "$DOWNLOAD_DIR/.urls"

    rm -f "$release_json" "$checksum_file" "$DOWNLOAD_DIR/.urls"

    # Check if any files were downloaded
    if ! ls "$DOWNLOAD_DIR"/*perekop* >/dev/null 2>&1; then
        msg "No packages were downloaded successfully"
        exit 1
    fi

    for pkg in perekop luci-app-perekop; do
        file=""
        for f in "$DOWNLOAD_DIR"/"$pkg"*; do
            if [ -f "$f" ]; then
                file=$(basename "$f")
                break
            fi
        done
        if [ -n "$file" ]; then
            msg "Installing $file..."
            pkg_install "$DOWNLOAD_DIR/$file"
            sleep 3
        fi
    done

    ru=""
    for f in "$DOWNLOAD_DIR"/luci-i18n-perekop-ru*; do
        if [ -f "$f" ]; then
            ru=$(basename "$f")
            break
        fi
    done
    if [ -n "$ru" ]; then
        if pkg_is_installed luci-i18n-perekop-ru; then
            msg "Upgrading Russian translation..."
            pkg_remove_prefix luci-i18n-perekop
            pkg_install "$DOWNLOAD_DIR/$ru"
        else
            msg "Русский язык интерфейса ставим? y/n (Install the Russian interface language?)"
            while true; do
                read -r RUS || { msg "Non-interactive input; skipping Russian translation."; break; }
                case $RUS in
                    y) pkg_remove_prefix luci-i18n-perekop; pkg_install "$DOWNLOAD_DIR/$ru"; break ;;
                    n) break ;;
                    *) echo "Введите y или n" ;;
                esac
            done
        fi
    fi


    find "$DOWNLOAD_DIR" -type f -name '*perekop*' -exec rm {} \;
}

check_system() {
    # Get router model
    MODEL=$(cat /tmp/sysinfo/model)
    msg "Router model: $MODEL"

    # Check OpenWrt version
    openwrt_version=$(cat /etc/openwrt_release | grep DISTRIB_RELEASE | cut -d"'" -f2 | cut -d'.' -f1)
    if [ "$openwrt_version" = "23" ]; then
        msg "OpenWrt 23.05 не поддерживается начиная с perekop 0.5.0"
        msg "Для OpenWrt 23.05 используйте perekop версии 0.4.11 или устанавливайте зависимости и perekop вручную"
        msg "Подробности: https://github.com/tangenx/perekop"
        exit 1
    fi

    # Check available space
    AVAILABLE_SPACE=$(df /overlay 2>/dev/null | awk 'NR==2 {print $4}')
    REQUIRED_SPACE=25600 # 25MB in KB, matches README

    case "$AVAILABLE_SPACE" in
        ''|*[!0-9]*)
            msg "Cannot determine free space on /overlay; continuing."
            ;;
        *)
            if [ "$AVAILABLE_SPACE" -lt "$REQUIRED_SPACE" ]; then
                msg "Error: Insufficient space in flash"
                msg "Available: $((AVAILABLE_SPACE/1024))MB"
                msg "Required: $((REQUIRED_SPACE/1024))MB"
                exit 1
            fi
            ;;
    esac

    if ! nslookup google.com >/dev/null 2>&1; then
        msg "DNS is not working."
        exit 1
    fi

    # Check version
    if command -v perekop > /dev/null 2>&1; then
        local version
        version=$(/usr/bin/perekop show_version 2> /dev/null)
        if [ -n "$version" ]; then
            version=$(echo "$version" | sed 's/^v//')
            local major
            local minor
            major=$(echo "$version" | cut -d. -f1)
            minor=$(echo "$version" | cut -d. -f2)

            # Compare version: must be >= 0.7.0
            if [ "$major" -gt 0 ] || { [ "$major" -eq 0 ] && [ "$minor" -ge 7 ]; }; then
                msg "Perekop version >= 0.7.0"
            else
                msg "Perekop version < 0.7.0"
                update_config
            fi
        else
            msg "Unknown perekop version"
            update_config
        fi
    fi

    if pkg_is_installed https-dns-proxy; then
        msg "Conflicting package detected: https-dns-proxy. Remove?"

        while true; do
                read -r -p '' DNSPROXY || { msg "Non-interactive input; cannot confirm removal. Exit"; exit 1; }
                case $DNSPROXY in

                yes|y|Y)
                    pkg_remove luci-app-https-dns-proxy
                    pkg_remove https-dns-proxy
                    pkg_remove_prefix luci-i18n-https-dns-proxy
                    break
                    ;;
                *)
                    msg "Exit"
                    exit 1
                    ;;
        esac
    done
    fi
}

xray_core() {
    # xray-core is managed by the OpenWrt package manager and is retained.
    if ! pkg_is_installed "^xray-core"; then
        msg "xray-core package is not installed; installing it..."
        pkg_install xray-core 2>/dev/null || {
            pkg_list_update
            pkg_install xray-core
        } || {
            msg "Failed to install xray-core. Aborted."
            exit 1
        }
    fi
}

xray_latest() {
    # Make sure xray-core is installed first (provides the init script)
    if ! pkg_is_installed "^xray-core"; then
        xray_core
    fi

    local installed_version repo_version answer
    installed_version=$(xray_get_version)
    if [ -n "$installed_version" ]; then
        msg "Installed Xray version: $installed_version (minimum required by perekop: $XRAY_REQUIRED_VERSION)"
    else
        msg "Xray is not installed. Minimum required by perekop: $XRAY_REQUIRED_VERSION"
    fi

    if [ "$XRAY_LATEST" -eq 1 ]; then
        xray_install_latest_xtls
        return $?
    fi

    if [ -n "$installed_version" ] && is_min_package_version "$installed_version" "$XRAY_HYSTERIA_MIN_VERSION"; then
        msg "Installed Xray already supports Hysteria2 ($installed_version >= $XRAY_HYSTERIA_MIN_VERSION)."
        return 0
    fi

    msg "Checking the xray-core version available in the OpenWrt package repository..."
    pkg_list_update >/dev/null 2>&1 || true
    repo_version=$(xray_repo_version)
    if [ -n "$repo_version" ]; then
        msg "Repository xray-core version for this firmware: $repo_version"
    else
        msg "Could not determine the repository xray-core version."
    fi

    if [ -n "$repo_version" ] && is_min_package_version "$repo_version" "$XRAY_HYSTERIA_MIN_VERSION"; then
        msg "Repository provides xray-core $repo_version with Hysteria2 support. Install/upgrade xray-core from the OpenWrt repository? y/n"
        read -r answer || answer=""
        if [ "$answer" = "y" ] || [ "$answer" = "Y" ]; then
            xray_install_from_repo || msg "Failed to install xray-core from the repository."
        fi
        return 0
    fi

    msg "Repository xray-core is below Hysteria2 support ($XRAY_HYSTERIA_MIN_VERSION) or unavailable. Download and install the latest Xray binary from XTLS releases? y/n"
    read -r answer || answer=""
    if [ "$answer" = "y" ] || [ "$answer" = "Y" ]; then
        xray_install_latest_xtls
    fi
}

main