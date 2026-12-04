#!/bin/bash
# ==========================================
# AUTO-UPDATE BOOTSTRAP - MIT FALLBACK
# ==========================================
# Version: 1.0.0
# Lädt Update-Engine von GitHub mit Fallback-Updater
# Ca. 110 Zeilen
#
# VERWENDUNG:
# Kopiere diesen Code-Block in dein Script
# ==========================================

auto_update() {
    # Konfiguration
    local ENGINE_URL="https://raw.githubusercontent.com/7onnie/AutoUpdater/main/lib/auto_update_engine.sh"
    local CACHE_DIR="/tmp/auto_update_cache"
    local CACHE_FILE="$CACHE_DIR/engine.sh"
    local CACHE_LIFETIME=1440  # 24 Stunden

    mkdir -p "$CACHE_DIR" 2>/dev/null

    # Versuche Bootstrap
    if [[ -f "$CACHE_FILE" && -n "$(find "$CACHE_FILE" -mmin -"$CACHE_LIFETIME" 2>/dev/null)" ]]; then
        source "$CACHE_FILE" && _auto_update_main "$UPDATE_MODE" "$@" && return 0
    fi

    # Engine nur bei HTTP 2xx + Shebang in den Cache (sonst wuerde eine Fehlerseite gesourced)
    local _EngineTmp="$CACHE_FILE.tmp.$$"
    if curl -fsS --max-time 30 "$ENGINE_URL" -o "$_EngineTmp" 2>/dev/null \
        && [[ -s "$_EngineTmp" && "$(head -n1 "$_EngineTmp")" == '#!/'*sh* ]] \
        && mv -f "$_EngineTmp" "$CACHE_FILE"; then
        source "$CACHE_FILE" && _auto_update_main "$UPDATE_MODE" "$@" && return 0
    fi
    rm -f "$_EngineTmp"

    # Bootstrap fehlgeschlagen - Fallback-Updater
    echo "⚠️  Engine nicht erreichbar - nutze Fallback-Updater"
    _fallback_updater "$@"
}

_au_split_version() {
    # Zerlegt "v1.10.0" in _AU_VER_FIELDS=(1 10 0). Rueckgabe 1 bei unlesbarer Version.
    local v="$1" f
    _AU_VER_FIELDS=()
    v="${v#[vV]}"
    case "$v" in
        ""|.*|*.|*..*) return 1 ;;
    esac
    local IFS='.'
    read -r -a _AU_VER_FIELDS <<< "$v"
    [[ ${#_AU_VER_FIELDS[@]} -gt 0 ]] || return 1
    for f in "${_AU_VER_FIELDS[@]}"; do
        [[ "$f" =~ ^[0-9]+$ ]] || return 1
    done
    return 0
}

# Rueckgabe: 0 = gleich, 1 = Remote neuer (Update), 2 = lokal neuer,
#            3 = Version nicht lesbar (KEIN Update, Meldung auf stderr).
# Feldweise numerisch; fehlende Felder = 0; fuehrendes v/V und Nullen ignoriert.
# Reines Bash 3.2 (kein sort -V, keine assoziativen Arrays).
_compare_versions() {
    local -a cur rem
    if ! _au_split_version "$1"; then
        echo "FEHLER: Lokale Version nicht lesbar: '$1' — kein Update" >&2
        return 3
    fi
    cur=("${_AU_VER_FIELDS[@]}")
    if ! _au_split_version "$2"; then
        echo "FEHLER: Remote-Version nicht lesbar: '$2' — kein Update" >&2
        return 3
    fi
    rem=("${_AU_VER_FIELDS[@]}")

    local n=${#cur[@]} i a b
    [[ ${#rem[@]} -gt $n ]] && n=${#rem[@]}
    for ((i = 0; i < n; i++)); do
        a="${cur[i]:-0}"
        b="${rem[i]:-0}"
        # fuehrende Nullen entfernen (kein Oktal, kein Ueberlauf)
        while [[ ${#a} -gt 1 && "${a:0:1}" == "0" ]]; do a="${a:1}"; done
        while [[ ${#b} -gt 1 && "${b:0:1}" == "0" ]]; do b="${b:1}"; done
        if [[ ${#a} -lt ${#b} ]]; then
            return 1
        elif [[ ${#a} -gt ${#b} ]]; then
            return 2
        elif [[ "$a" < "$b" ]]; then
            return 1
        elif [[ "$a" > "$b" ]]; then
            return 2
        fi
    done
    return 0
}

_fallback_updater() {
    # Argumente: die Originalargumente des Skripts (fuer den exec-Neustart unten)
    # Minimaler GitHub Release Updater als Fallback
    command -v curl &> /dev/null || { echo "❌ curl nicht gefunden"; return 1; }

    local github_user="${UPDATE_GITHUB_USER:-}"
    local github_repo="${UPDATE_GITHUB_REPO:-}"
    local github_token="${UPDATE_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}"
    local release_tag="${UPDATE_RELEASE_TAG:-latest}"

    [[ -z "$github_user" || -z "$github_repo" ]] && echo "❌ UPDATE_GITHUB_USER/REPO fehlen" && return 1

    local api_url
    [[ "$release_tag" == "latest" ]] && api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/latest" || api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/tags/${release_tag}"

    local curl_headers=()
    [[ -n "$github_token" ]] && curl_headers+=("-H" "Authorization: Bearer $github_token")
    curl_headers+=("-H" "Accept: application/vnd.github.v3+json")

    echo "ℹ️  Prüfe auf Updates (Fallback)..."
    local release_info
    release_info=$(curl -sS --max-time 30 "${curl_headers[@]}" "$api_url" 2>&1)
    [[ $? -ne 0 ]] && echo "❌ GitHub API nicht erreichbar" && return 1

    local remote_version asset_url

    if command -v python3 &> /dev/null; then
        remote_version=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data.get('tag_name', ''))" 2>/dev/null)
        asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=data.get('assets', []); print(assets[0]['browser_download_url'] if assets else '')" 2>/dev/null)
    elif command -v jq &> /dev/null; then
        remote_version=$(echo "$release_info" | jq -r '.tag_name // empty')
        asset_url=$(echo "$release_info" | jq -r '.assets[0].browser_download_url // empty')
    else
        echo "❌ python3 oder jq erforderlich"
        return 1
    fi

    [[ -z "$remote_version" ]] && echo "❌ Remote-Version nicht ermittelbar" && return 1

    local current_version="${SCRIPT_VERSION:-unknown}"
    local _VersionCmp

    # Numerischer Vergleich (#11) statt Textvergleich: 1.9 -> 1.10 ist ein Update
    _compare_versions "$current_version" "$remote_version"
    _VersionCmp=$?

    if [[ $_VersionCmp -eq 0 ]]; then
        echo "✅ Script ist aktuell ($current_version)"
        return 0
    elif [[ $_VersionCmp -eq 2 ]]; then
        echo "⚠️  Lokale Version ($current_version) ist neuer als Remote ($remote_version)"
        return 0
    elif [[ $_VersionCmp -eq 3 ]]; then
        echo "❌ Version nicht lesbar (lokal '$current_version', remote '$remote_version') — Update abgebrochen"
        return 1
    fi

    echo "ℹ️  Update verfügbar: $current_version → $remote_version"

    [[ -z "$asset_url" ]] && echo "❌ Kein Asset gefunden" && return 1

    echo "ℹ️  Lade Update herunter..."
    local temp_download="/tmp/auto_update_download_$$"

    # Fail-closed (Issue #7): nur HTTP 2xx, nicht leer, Shebang vorhanden.
    local http_code
    http_code=$(curl -fsS --max-time 30 -L -w '%{http_code}' "${curl_headers[@]}" -o "$temp_download" "$asset_url") || {
        echo "❌ Download fehlgeschlagen (HTTP ${http_code:-?})"
        rm -f "$temp_download"
        return 1
    }
    if [[ "$http_code" != 2?? ]]; then
        echo "❌ Download fehlgeschlagen (HTTP $http_code)"
        rm -f "$temp_download"
        return 1
    fi
    if [[ ! -s "$temp_download" || "$(head -n1 "$temp_download")" != '#!/'*sh* ]]; then
        echo "❌ Heruntergeladene Datei ist leer oder kein Shell-Script — Update abgebrochen"
        rm -f "$temp_download"
        return 1
    fi

    # Backup
    local backup_path="${0}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$0" "$backup_path" 2>/dev/null

    # Atomar ersetzen: Temp-Datei im Zielordner, dann mv
    local tmp_new="${0}.update.$$"
    cp -p "$0" "$tmp_new" 2>/dev/null || true
    if cat "$temp_download" > "$tmp_new" && chmod +x "$tmp_new" && mv -f "$tmp_new" "$0"; then
        rm -f "$temp_download"
        echo "✅ Update auf Version $remote_version abgeschlossen"
        echo "ℹ️  Script wird neu gestartet..."
        exec "$0" "$@"
    else
        echo "❌ Script-Update fehlgeschlagen"
        rm -f "$tmp_new" "$temp_download"
        return 1
    fi
}

# ANLEITUNG:
# Gleiche Verwendung wie bootstrap_minimal.sh, aber mit Fallback-Funktion
# die auch funktioniert wenn das AutoUpdater-Repo nicht erreichbar ist.
