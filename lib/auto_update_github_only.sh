#!/bin/bash
# ==========================================
# AUTO-UPDATE ENGINE - GITHUB RELEASE ONLY
# ==========================================
# Version: 1.1.0
# Kompakte Version nur für GitHub Release Updates
# ==========================================

UPDATE_VERBOSE="${UPDATE_VERBOSE:-0}"
UPDATE_DRY_RUN="${UPDATE_DRY_RUN:-0}"
# Fail-closed (Issue #5): nur "0" erlaubt Schreibzugriffe, jeder andere Wert gilt als Dry-Run.
case "$UPDATE_DRY_RUN" in 0|1) ;; *) UPDATE_DRY_RUN=1 ;; esac
UPDATE_TIMEOUT="${UPDATE_TIMEOUT:-30}"
UPDATE_BACKUP="${UPDATE_BACKUP:-1}"

_log() {
    local level="$1"
    shift
    case "$level" in
        INFO)  echo "ℹ️  $*" ;;
        SUCCESS) echo "✅ $*" ;;
        WARN)  echo "⚠️  $*" ;;
        ERROR) echo "❌ $*" ;;
        # DEBUG nach stderr: stdout ist der Datenstrom, aus dem Skriptinhalt
        # gesammelt wird ($(...)) — Diagnosen duerfen dort nie landen (Issue #4).
        DEBUG) [[ "$UPDATE_VERBOSE" == "1" ]] && echo "🔍 $*" >&2 ;;
    esac
}

# Laedt <url> nach <out>. Gueltig NUR bei HTTP 2xx (fail-closed, Issue #7):
# -f lehnt >=400 ab, zusaetzlich wird der gemeldete Status geprueft.
# Bei jedem Fehler wird <out> entfernt und 1 zurueckgegeben.
_au_fetch() {
    local out="$1"; shift
    local code
    code=$(curl -fsS --max-time "$UPDATE_TIMEOUT" -L -w '%{http_code}' -o "$out" "$@") || {
        rm -f "$out"
        _log ERROR "Download fehlgeschlagen (HTTP ${code:-?})"
        return 1
    }
    case "$code" in
        2??) return 0 ;;
    esac
    rm -f "$out"
    _log ERROR "Download fehlgeschlagen (HTTP ${code:-?})"
    return 1
}

_backup_script() {
    local script_path="$1"
    [[ "$UPDATE_BACKUP" != "1" ]] && return 0

    local backup_path="${script_path}.backup.$(date +%Y%m%d_%H%M%S)"
    if cp "$script_path" "$backup_path" 2>/dev/null; then
        echo "$backup_path"
        return 0
    fi
    return 1
}

_preserve_sensitive_vars() {
    local old_script="$1"
    local new_content="$2"

    # Extrahiere GITHUB_TOKEN aus altem Script
    local old_token=""
    if [[ -f "$old_script" ]]; then
        old_token=$(grep -E '^GITHUB_TOKEN=' "$old_script" | head -1 | cut -d'"' -f2 2>/dev/null || echo "")
    fi

    # Extrahiere GITHUB_TOKEN aus der neuen, ausgelieferten Version
    local new_token=""
    new_token=$(echo "$new_content" | grep -E '^GITHUB_TOKEN=' | head -1 | cut -d'"' -f2 2>/dev/null || echo "")

    if [[ -n "$new_token" ]]; then
        # Ein rotierter Token wurde ausgeliefert: er hat Vorrang vor dem alten Token,
        # sonst wäre Token-Rotation über ein Release nie möglich (Issue #1).
        _log DEBUG "Neuer GitHub-Token in ausgelieferter Version erkannt, wird übernommen"
    elif [[ -n "$old_token" ]]; then
        _log DEBUG "Preserving GitHub token in updated version"

        # Token in new_content ersetzen
        # Matcht: GITHUB_TOKEN="" oder GITHUB_TOKEN="ghp_xxx"
        new_content=$(echo "$new_content" | sed "s|^GITHUB_TOKEN=\"[^\"]*\"|GITHUB_TOKEN=\"$old_token\"|g")
    fi

    # Rückgabe des (ggf. modifizierten) Contents
    echo "$new_content"
}

_self_replace() {
    local script_path="$1"
    local new_content="$2"

    [[ "$UPDATE_DRY_RUN" == "1" ]] && _log INFO "[DRY-RUN] Würde Script aktualisieren: $script_path" && return 0

    # Fail-closed (Issue #7): nur nicht-leerer Inhalt mit Shebang wird installiert.
    if [[ -z "$new_content" ]]; then
        _log ERROR "Neue Version ist leer — Update abgebrochen"
        return 1
    fi
    local first_line="${new_content%%$'\n'*}"
    if [[ "$first_line" != '#!/'*sh* ]]; then
        _log ERROR "Neue Version ist kein gültiges Shell-Script — Update abgebrochen"
        return 1
    fi

    # NEU: Sensitive Variablen preserven
    new_content=$(_preserve_sensitive_vars "$script_path" "$new_content")

    local backup_path
    backup_path=$(_backup_script "$script_path")

    # Atomar: Temp-Datei im Zielverzeichnis (gleiches Dateisystem), dann mv.
    # Bei jedem Fehler bleibt das bisherige Skript unangetastet.
    local tmp_path="${script_path}.update.$$"
    cp -p "$script_path" "$tmp_path" 2>/dev/null || true
    if printf '%s\n' "$new_content" > "$tmp_path" && chmod +x "$tmp_path" && mv -f "$tmp_path" "$script_path"; then
        _log SUCCESS "Script erfolgreich aktualisiert"
        find "$(dirname "$script_path")" -name "$(basename "$script_path").backup.*" -type f | sort -r | tail -n +4 | xargs rm -f 2>/dev/null
        return 0
    else
        rm -f "$tmp_path"
        _log ERROR "Script-Update fehlgeschlagen"
        return 1
    fi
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

auto_update_github() {
    # Dependencies
    command -v curl &> /dev/null || { _log ERROR "curl nicht gefunden"; return 1; }

    # Konfiguration
    local github_user="${UPDATE_GITHUB_USER:-}"
    local github_repo="${UPDATE_GITHUB_REPO:-}"
    local github_token="${GITHUB_TOKEN:-${GITHUB_TOKEN:-}}"
    local release_tag="${UPDATE_RELEASE_TAG:-latest}"
    local asset_name="${UPDATE_ASSET_NAME:-}"

    [[ -z "$github_user" || -z "$github_repo" ]] && _log ERROR "UPDATE_GITHUB_USER und UPDATE_GITHUB_REPO erforderlich" && return 1

    # API URL
    local api_url
    if [[ "$release_tag" == "latest" ]]; then
        api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/latest"
    else
        api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/tags/${release_tag}"
    fi

    # Headers
    local curl_headers=()
    [[ -n "$github_token" ]] && curl_headers+=("-H" "Authorization: Bearer $github_token")
    curl_headers+=("-H" "Accept: application/vnd.github.v3+json")

    # Release-Info abrufen
    _log INFO "Prüfe auf Updates..."
    local release_info
    release_info=$(curl -sS --max-time "$UPDATE_TIMEOUT" "${curl_headers[@]}" "$api_url" 2>&1)

    [[ $? -ne 0 ]] && _log ERROR "GitHub API nicht erreichbar" && return 1

    # Parse mit Python oder jq
    local remote_version asset_url

    if command -v python3 &> /dev/null; then
        remote_version=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data.get('tag_name', ''))" 2>/dev/null)

        if [[ -n "$asset_name" ]]; then
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=[a for a in data.get('assets', []) if a['name']=='${asset_name}']; print(assets[0]['url'] if assets else '')" 2>/dev/null)
            else
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=[a for a in data.get('assets', []) if a['name']=='${asset_name}']; print(assets[0]['browser_download_url'] if assets else '')" 2>/dev/null)
            fi
        else
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=data.get('assets', []); print(assets[0]['url'] if assets else '')" 2>/dev/null)
            else
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=data.get('assets', []); print(assets[0]['browser_download_url'] if assets else '')" 2>/dev/null)
            fi
        fi
    elif command -v jq &> /dev/null; then
        remote_version=$(echo "$release_info" | jq -r '.tag_name // empty')

        if [[ -n "$asset_name" ]]; then
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | jq -r ".assets[] | select(.name==\"${asset_name}\") | .url // empty")
            else
                asset_url=$(echo "$release_info" | jq -r ".assets[] | select(.name==\"${asset_name}\") | .browser_download_url // empty")
            fi
        else
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | jq -r '.assets[0].url // empty')
            else
                asset_url=$(echo "$release_info" | jq -r '.assets[0].browser_download_url // empty')
            fi
        fi
    else
        _log ERROR "Weder python3 noch jq gefunden"
        return 1
    fi

    [[ -z "$remote_version" ]] && _log ERROR "Remote-Version nicht ermittelbar" && return 1

    # Versions-Vergleich
    local current_version="${SCRIPT_VERSION:-unknown}"
    _compare_versions "$current_version" "$remote_version"
    local version_cmp=$?

    if [[ $version_cmp -eq 0 ]]; then
        _log SUCCESS "Script ist bereits aktuell ($current_version)"
        return 0
    elif [[ $version_cmp -eq 2 ]]; then
        _log WARN "Lokale Version ($current_version) ist neuer als Remote ($remote_version)"
        return 0
    elif [[ $version_cmp -eq 3 ]]; then
        _log ERROR "Version nicht lesbar (lokal '$current_version', remote '$remote_version') — Update abgebrochen" >&2
        return 1
    fi

    _log INFO "Update verfügbar: $current_version → $remote_version"

    # Download
    [[ -z "$asset_url" ]] && _log ERROR "Kein Asset im Release gefunden" && return 1

    _log INFO "Lade Update herunter..."
    local temp_download="/tmp/auto_update_download_$$"

    # Für API-URLs (private Repos): Setze Accept Header für Binary Download
    local download_headers=()
    if [[ "$asset_url" == *"api.github.com"* ]]; then
        if [[ -n "$github_token" ]]; then
            download_headers+=("-H" "Authorization: Bearer $github_token")
        fi
        download_headers+=("-H" "Accept: application/octet-stream")
    else
        download_headers=("${curl_headers[@]}")
    fi

    _au_fetch "$temp_download" "${download_headers[@]}" "$asset_url" || return 1

    # Archive-Handling
    if [[ "$asset_name" == *.tar.gz || "$asset_name" == *.zip ]]; then
        local extract_dir="/tmp/auto_update_extract_$$"
        mkdir -p "$extract_dir"

        if [[ "$asset_name" == *.tar.gz ]]; then
            tar -xzf "$temp_download" -C "$extract_dir" 2>/dev/null
        elif [[ "$asset_name" == *.zip ]]; then
            unzip -q "$temp_download" -d "$extract_dir" 2>/dev/null
        fi

        local script_file
        script_file=$(find "$extract_dir" -type f -name "*.sh" | head -n1)
        if [[ -z "$script_file" ]]; then
            script_file=$(find "$extract_dir" -type f -name "*.command" | head -n1)
        fi

        [[ -z "$script_file" ]] && _log ERROR "Kein Shell-Script im Archive (.sh oder .command)" && rm -rf "$temp_download" "$extract_dir" && return 1

        _self_replace "$0" "$(cat "$script_file")" || { rm -rf "$temp_download" "$extract_dir"; return 1; }

        # Zusätzliche Dateien nur bei eindeutigem Normallauf schreiben (fail-closed,
        # Issue #5): alles außer UPDATE_DRY_RUN=0 gilt als Dry-Run.
        [[ "$UPDATE_DRY_RUN" != "0" ]] && _log INFO "[DRY-RUN] Würde DEP und zusätzliche Scripts nicht schreiben"

        # Dependencies kopieren
        if [[ "$UPDATE_DRY_RUN" == "0" && -d "$extract_dir/DEP" ]]; then
            local dep_target="$(dirname "$0")/DEP"
            _log INFO "Kopiere Dependencies nach $dep_target"
            mkdir -p "$dep_target"
            cp -r "$extract_dir/DEP/"* "$dep_target/" 2>/dev/null
        fi

        # Kopiere weitere Scripts aus dem Archive (z.B. Uninstall-Scripts)
        local script_target_dir="$(dirname "$0")"
        local current_script_name="$(basename "$0")"
        local additional_scripts=$(find "$extract_dir" -maxdepth 1 -type f \( -name "*.sh" -o -name "*.command" \) ! -name "$current_script_name")

        if [[ "$UPDATE_DRY_RUN" == "0" && -n "$additional_scripts" ]]; then
            _log DEBUG "Kopiere zusätzliche Scripts: $additional_scripts"
            while IFS= read -r script; do
                cp "$script" "$script_target_dir/" 2>/dev/null && chmod +x "$script_target_dir/$(basename "$script")"
            done <<< "$additional_scripts"
        fi

        rm -rf "$temp_download" "$extract_dir"
    else
        # Direkter Replace
        _self_replace "$0" "$(cat "$temp_download")" || { rm -f "$temp_download"; return 1; }
        rm -f "$temp_download"
    fi

    _log SUCCESS "Update auf Version $remote_version abgeschlossen"
    _log INFO "Script wird neu gestartet..."

    [[ "$UPDATE_DRY_RUN" != "1" ]] && exec "$0" "$@"
    return 0
}

# Direkter Aufruf
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "GitHub Release Update Module v1.0.0"
    echo "Verwendung: source auto_update_github_only.sh && auto_update_github"
    exit 1
fi
