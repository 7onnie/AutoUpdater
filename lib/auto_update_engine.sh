#!/bin/bash
# ==========================================
# AUTO-UPDATE ENGINE - CORE MODULE
# ==========================================
# Version: 1.1.0
# Author: Claude Code
# Repository: https://github.com/7onnie/AutoUpdater
#
# Universelle Auto-Update-Funktion für Shell-Scripts
# Unterstützt 3 Update-Modi:
# - github_release: GitHub Releases mit Assets
# - git_pull: Git Repository Updates
# - direct_download: Direkter Download einzelner Dateien
#
# Verwendung:
#   source auto_update_engine.sh
#   _auto_update_main <mode> [options]
# ==========================================

# ==========================================
# GLOBALE KONFIGURATION
# ==========================================

# Verbose-Modus (0=aus, 1=an)
UPDATE_VERBOSE="${UPDATE_VERBOSE:-0}"

# Dry-Run Modus (0=aus, 1=an)
UPDATE_DRY_RUN="${UPDATE_DRY_RUN:-0}"
# Fail-closed (Issue #5): nur "0" erlaubt Schreibzugriffe, jeder andere Wert gilt als Dry-Run.
case "$UPDATE_DRY_RUN" in 0|1) ;; *) UPDATE_DRY_RUN=1 ;; esac

# Log-Datei (leer = kein Logging)
UPDATE_LOG="${UPDATE_LOG:-}"

# Cache-Verzeichnis
UPDATE_CACHE_DIR="${UPDATE_CACHE_DIR:-/tmp/auto_update_cache}"

# Cache-Lifetime in Minuten (1440 = 24 Stunden)
UPDATE_CACHE_LIFETIME="${UPDATE_CACHE_LIFETIME:-1440}"

# Timeout für curl in Sekunden
UPDATE_TIMEOUT="${UPDATE_TIMEOUT:-30}"

# Backup bei Self-Replace (0=aus, 1=an)
UPDATE_BACKUP="${UPDATE_BACKUP:-1}"

# ==========================================
# UTILITY FUNKTIONEN
# ==========================================

_log() {
    local level="$1"
    shift
    local message="$*"

    # Console-Output
    case "$level" in
        INFO)  echo "ℹ️  $message" ;;
        SUCCESS) echo "✅ $message" ;;
        WARN)  echo "⚠️  $message" ;;
        ERROR) echo "❌ $message" ;;
        # DEBUG nach stderr: stdout ist der Datenstrom, aus dem Skriptinhalt
        # gesammelt wird ($(...)) — Diagnosen duerfen dort nie landen (Issue #4).
        DEBUG) [[ "$UPDATE_VERBOSE" == "1" ]] && echo "🔍 $message" >&2 ;;
    esac

    # Log-Datei
    if [[ -n "$UPDATE_LOG" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" >> "$UPDATE_LOG"
    fi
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

_check_dependencies() {
    local deps=("$@")
    for dep in "${deps[@]}"; do
        if ! command -v "$dep" &> /dev/null; then
            _log ERROR "Erforderliche Abhängigkeit nicht gefunden: $dep"
            return 1
        fi
    done
    return 0
}

_get_cache_file() {
    local cache_key="$1"
    echo "$UPDATE_CACHE_DIR/${cache_key// /_}.cache"
}

_is_cache_valid() {
    local cache_file="$1"

    if [[ ! -f "$cache_file" ]]; then
        return 1
    fi

    # Prüfe Alter der Cache-Datei
    if [[ -n "$(find "$cache_file" -mmin -"$UPDATE_CACHE_LIFETIME" 2>/dev/null)" ]]; then
        return 0
    fi

    return 1
}

_backup_script() {
    local script_path="$1"

    if [[ "$UPDATE_BACKUP" != "1" ]]; then
        return 0
    fi

    local backup_path="${script_path}.backup.$(date +%Y%m%d_%H%M%S)"

    if cp "$script_path" "$backup_path" 2>/dev/null; then
        _log DEBUG "Backup erstellt: $backup_path"
        echo "$backup_path"
        return 0
    else
        _log WARN "Backup konnte nicht erstellt werden"
        return 1
    fi
}

_rollback_script() {
    local script_path="$1"
    local backup_path="$2"

    if [[ -f "$backup_path" ]]; then
        _log WARN "Rollback wird durchgeführt..."
        if cp "$backup_path" "$script_path"; then
            _log SUCCESS "Rollback erfolgreich"
            return 0
        fi
    fi

    _log ERROR "Rollback fehlgeschlagen"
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

    if [[ "$UPDATE_DRY_RUN" == "1" ]]; then
        _log INFO "[DRY-RUN] Würde Script aktualisieren: $script_path"
        return 0
    fi

    # Zentrale Validierung für ALLE Update-Pfade (Release-Asset, Archive, Direct):
    # neuer Inhalt muss wie ein Shell-Script aussehen UND parsen — sonst ersetzt
    # eine HTTP-Fehlerseite (429 Rate-Limit, 404) das Live-Script.
    if [[ -z "$new_content" ]]; then
        _log ERROR "Neue Version ist leer — Update abgebrochen"
        return 1
    fi
    local _val_tmp="/tmp/auto_update_validate_$$"
    printf '%s\n' "$new_content" > "$_val_tmp"
    if ! head -n1 "$_val_tmp" | grep -q '^#!/.*sh' || ! bash -n "$_val_tmp" 2>/dev/null; then
        _log ERROR "Neue Version ist kein gültiges Shell-Script — Update abgebrochen"
        rm -f "$_val_tmp"
        return 1
    fi
    rm -f "$_val_tmp"

    # NEU: Sensitive Variablen preserven
    new_content=$(_preserve_sensitive_vars "$script_path" "$new_content")

    # Backup erstellen
    local backup_path
    backup_path=$(_backup_script "$script_path")

    # Atomar: Temp-Datei im Zielverzeichnis (gleiches Dateisystem), dann mv.
    # Bei jedem Fehler bleibt das bisherige Skript unangetastet.
    local tmp_path="${script_path}.update.$$"
    cp -p "$script_path" "$tmp_path" 2>/dev/null || true
    if printf '%s\n' "$new_content" > "$tmp_path" && chmod +x "$tmp_path" && mv -f "$tmp_path" "$script_path"; then
        _log SUCCESS "Script erfolgreich aktualisiert"

        # Backup aufräumen (nur letztes behalten)
        find "$(dirname "$script_path")" -maxdepth 1 -name "$(basename "$script_path").backup.*" -type f | sort -r | tail -n +4 | xargs rm -f 2>/dev/null

        return 0
    else
        rm -f "$tmp_path"
        _log ERROR "Script-Update fehlgeschlagen"
        return 1
    fi
}

# Loest einen (evtl. relativen) Skriptpfad in einen absoluten auf — ohne
# realpath/readlink -f (unter macOS nicht zuverlaessig). Muss VOR jedem cd laufen.
# Ausgabe: absoluter Pfad; Rueckgabe 1, wenn das Verzeichnis nicht aufloesbar ist.
_au_abs_path() {
    local p="$1" dir base
    case "$p" in
        */*) dir="${p%/*}"; base="${p##*/}" ;;
        *)   dir="."; base="$p" ;;
    esac
    [[ -z "$dir" ]] && dir="/"
    dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
    if [[ "$dir" == "/" ]]; then
        echo "/$base"
    else
        echo "$dir/$base"
    fi
}

_extract_version_from_script() {
    local script_path="$1"
    local version_pattern="${2:-SCRIPT_VERSION=}"

    grep "^${version_pattern}" "$script_path" | head -n1 | cut -d'"' -f2 | tr -d "'"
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

# ==========================================
# GITHUB RELEASE UPDATE MODE
# ==========================================

_update_github_release() {
    _log DEBUG "Starte GitHub Release Update-Modus"

    # Dependencies prüfen
    if ! _check_dependencies curl; then
        return 1
    fi

    # Konfiguration aus Umgebungsvariablen
    local github_user="${UPDATE_GITHUB_USER:-}"
    local github_repo="${UPDATE_GITHUB_REPO:-}"
    local github_token="${GITHUB_TOKEN:-${GITHUB_TOKEN:-}}"
    local release_tag="${UPDATE_RELEASE_TAG:-latest}"
    local asset_name="${UPDATE_ASSET_NAME:-}"
    local is_archive="${UPDATE_IS_ARCHIVE:-0}"

    # Validierung
    if [[ -z "$github_user" || -z "$github_repo" ]]; then
        _log ERROR "UPDATE_GITHUB_USER und UPDATE_GITHUB_REPO müssen gesetzt sein"
        return 1
    fi

    # API URL konstruieren
    local api_url
    if [[ "$release_tag" == "latest" ]]; then
        api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/latest"
    else
        api_url="https://api.github.com/repos/${github_user}/${github_repo}/releases/tags/${release_tag}"
    fi

    _log DEBUG "API URL: $api_url"

    # Cache-Check
    local cache_file
    cache_file=$(_get_cache_file "github_${github_user}_${github_repo}_${release_tag}")

    # Headers für API-Request
    local curl_headers=()
    if [[ -n "$github_token" ]]; then
        curl_headers+=("-H" "Authorization: Bearer $github_token")
    fi
    curl_headers+=("-H" "Accept: application/vnd.github.v3+json")

    # Release-Info abrufen
    _log INFO "Prüfe auf Updates..."
    local release_info
    # -f: bei HTTP-Fehlern (429 Rate-Limit, 404) exit != 0 — sonst landet der
    # Fehler-Body als "Release-Info" im Cache und vergiftet auch Folge-Läufe.
    release_info=$(curl -fsS --max-time "$UPDATE_TIMEOUT" "${curl_headers[@]}" "$api_url" 2>&1)

    if [[ $? -ne 0 ]]; then
        _log ERROR "GitHub API nicht erreichbar: $release_info"

        # Versuche Cache zu nutzen
        if _is_cache_valid "$cache_file"; then
            _log INFO "Nutze gecachte Release-Info"
            release_info=$(cat "$cache_file")
        else
            return 1
        fi
    else
        # Cache aktualisieren
        mkdir -p "$UPDATE_CACHE_DIR"
        echo "$release_info" > "$cache_file"
    fi

    # Release-Info parsen (Python oder jq)
    local remote_version asset_url

    if command -v python3 &> /dev/null; then
        remote_version=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data.get('tag_name', ''))" 2>/dev/null)

        if [[ -n "$asset_name" ]]; then
            # Suche nach spezifischem Asset
            # Für private Repos: Nutze API-URL statt browser_download_url
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=[a for a in data.get('assets', []) if a['name']=='${asset_name}']; print(assets[0]['url'] if assets else '')" 2>/dev/null)
            else
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=[a for a in data.get('assets', []) if a['name']=='${asset_name}']; print(assets[0]['browser_download_url'] if assets else '')" 2>/dev/null)
            fi
        else
            # Nimm erstes Asset
            if [[ -n "$github_token" ]]; then
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=data.get('assets', []); print(assets[0]['url'] if assets else '')" 2>/dev/null)
            else
                asset_url=$(echo "$release_info" | python3 -c "import sys, json; data=json.load(sys.stdin); assets=data.get('assets', []); print(assets[0]['browser_download_url'] if assets else '')" 2>/dev/null)
            fi
        fi
    elif command -v jq &> /dev/null; then
        remote_version=$(echo "$release_info" | jq -r '.tag_name // empty')

        if [[ -n "$asset_name" ]]; then
            # Für private Repos: Nutze API-URL statt browser_download_url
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
        _log ERROR "Weder python3 noch jq gefunden - kann Release-Info nicht parsen"
        return 1
    fi

    if [[ -z "$remote_version" ]]; then
        _log ERROR "Konnte Remote-Version nicht ermitteln"
        return 1
    fi

    _log DEBUG "Remote-Version: $remote_version"

    # Versions-Vergleich
    local current_version="${SCRIPT_VERSION:-unknown}"
    _log DEBUG "Aktuelle Version: $current_version"

    _compare_versions "$current_version" "$remote_version"
    local version_cmp=$?

    if [[ $version_cmp -eq 0 ]]; then
        _log SUCCESS "Script ist bereits auf dem neuesten Stand ($current_version)"
        return 0
    elif [[ $version_cmp -eq 2 ]]; then
        _log WARN "Lokale Version ($current_version) ist neuer als Remote ($remote_version)"
        return 0
    elif [[ $version_cmp -eq 3 ]]; then
        _log ERROR "Version nicht lesbar (lokal '$current_version', remote '$remote_version') — Update abgebrochen" >&2
        return 1
    fi

    _log INFO "Update verfügbar: $current_version → $remote_version"

    # Asset herunterladen
    if [[ -z "$asset_url" ]]; then
        _log ERROR "Kein Asset gefunden im Release"
        return 1
    fi

    _log INFO "Lade Update herunter..."
    _log DEBUG "Asset URL: $asset_url"

    local temp_download="/tmp/auto_update_download_$$"

    # Für API-URLs (private Repos): Setze Accept Header für Binary Download
    local download_headers=()
    if [[ "$asset_url" == *"api.github.com"* ]]; then
        # Für API-URLs: Nur Authorization + octet-stream Accept
        if [[ -n "$github_token" ]]; then
            download_headers+=("-H" "Authorization: Bearer $github_token")
        fi
        download_headers+=("-H" "Accept: application/octet-stream")
    else
        # Für normale URLs: Alle Headers
        download_headers=("${curl_headers[@]}")
    fi

    # -f: HTTP-Fehlerseite (429/404) darf nicht als Download-Ergebnis gelten —
    # sie würde sonst via _self_replace das Live-Script ersetzen.
    if ! _au_fetch "$temp_download" "${download_headers[@]}" "$asset_url"; then
        return 1
    fi

    # Archive entpacken oder Script direkt ersetzen
    if [[ "$is_archive" == "1" || "$asset_name" == *.tar.gz || "$asset_name" == *.zip ]]; then
        _log INFO "Entpacke Archive..."

        local extract_dir="/tmp/auto_update_extract_$$"
        mkdir -p "$extract_dir"

        if [[ "$asset_name" == *.tar.gz ]]; then
            # Entpacken mit Fehler-Logging
            if ! tar -xzf "$temp_download" -C "$extract_dir" 2>&1; then
                _log ERROR "Fehler beim Entpacken des Archives"
                rm -rf "$temp_download" "$extract_dir"
                return 1
            fi
            _log DEBUG "Extracted to: $extract_dir"
            _log DEBUG "Extract dir contents: $(ls -la "$extract_dir" 2>/dev/null | head -20)"
        elif [[ "$asset_name" == *.zip ]]; then
            if ! unzip -q "$temp_download" -d "$extract_dir" 2>&1; then
                _log ERROR "Fehler beim Entpacken des Archives"
                rm -rf "$temp_download" "$extract_dir"
                return 1
            fi
        fi

        # Suche nach Script in extrahiertem Inhalt (.sh oder .command)
        local script_file
        script_file=$(find "$extract_dir" -type f -name "*.sh" | head -n1)
        _log DEBUG "Found .sh files: $(find "$extract_dir" -type f -name '*.sh')"
        if [[ -z "$script_file" ]]; then
            script_file=$(find "$extract_dir" -type f -name "*.command" | head -n1)
            _log DEBUG "Found .command files: $(find "$extract_dir" -type f -name '*.command')"
        fi

        if [[ -z "$script_file" ]]; then
            _log ERROR "Kein Shell-Script im Archive gefunden (.sh oder .command)"
            _log DEBUG "All files in extract_dir: $(find "$extract_dir" -type f)"
            rm -rf "$temp_download" "$extract_dir"
            return 1
        fi

        # Script ersetzen
        if ! _self_replace "$0" "$(cat "$script_file")"; then
            rm -rf "$temp_download" "$extract_dir"
            return 1
        fi

        # Zusätzliche Dateien (DEP, weitere Scripts) nur bei eindeutigem Normallauf
        # schreiben (fail-closed, Issue #5): alles außer UPDATE_DRY_RUN=0 gilt als Dry-Run.
        if [[ "$UPDATE_DRY_RUN" != "0" ]]; then
            _log INFO "[DRY-RUN] Würde DEP und zusätzliche Scripts nicht schreiben"
        fi

        # Zusätzliche Dateien kopieren (Dependencies, etc.)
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
        # Direkter Script-Replace
        if ! _self_replace "$0" "$(cat "$temp_download")"; then
            rm -f "$temp_download"
            return 1
        fi

        rm -f "$temp_download"
    fi

    _log SUCCESS "Update auf Version $remote_version abgeschlossen"
    _log INFO "Script wird neu gestartet..."

    if [[ "$UPDATE_DRY_RUN" != "1" ]]; then
        exec "$0" ${_AU_ORIG_ARGS[@]+"${_AU_ORIG_ARGS[@]}"}
    fi

    return 0
}

# ==========================================
# GIT PULL UPDATE MODE
# ==========================================

_update_git_pull() {
    _log DEBUG "Starte Git Pull Update-Modus"

    # Dependencies prüfen
    if ! _check_dependencies git; then
        return 1
    fi

    # Konfiguration
    local repo_path="${UPDATE_GIT_REPO_PATH:-}"
    local branch="${UPDATE_GIT_BRANCH:-master}"

    # Skriptpfad VOR cd/git absolut aufloesen — sonst zeigt der Neustart nach dem
    # Update (exec) ins Leere, weil das Arbeitsverzeichnis gewechselt wurde.
    local script_path
    if ! script_path=$(_au_abs_path "$0"); then
        _log ERROR "Skriptpfad nicht aufloesbar: $0 — Update abgebrochen"
        return 1
    fi

    # Wenn kein Repo-Path angegeben, versuche aus Script-Location zu ermitteln
    if [[ -z "$repo_path" ]]; then
        repo_path=$(cd "$(dirname "$script_path")" && git rev-parse --show-toplevel 2>/dev/null)
    fi

    if [[ -z "$repo_path" || ! -d "$repo_path/.git" ]]; then
        _log ERROR "Kein Git-Repository gefunden"
        return 1
    fi

    _log DEBUG "Repository: $repo_path"

    # Kein cd ins Repo (Issue #10): das Arbeitsverzeichnis des Aufrufers bleibt
    # unveraendert — alle Git-Aufrufe laufen per `git -C`.

    # Aktuellen Commit speichern
    local current_commit
    current_commit=$(git -C "$repo_path" rev-parse HEAD)

    _log INFO "Prüfe auf Updates..."

    # Fetch ohne Pull (nur prüfen)
    if ! git -C "$repo_path" fetch origin "$branch" --quiet 2>/dev/null; then
        _log ERROR "Git fetch fehlgeschlagen"
        return 1
    fi

    # Remote Commit
    local remote_commit
    remote_commit=$(git -C "$repo_path" rev-parse "origin/$branch")

    if [[ "$current_commit" == "$remote_commit" ]]; then
        _log SUCCESS "Repository ist bereits auf dem neuesten Stand"
        return 0
    fi

    _log INFO "Update verfügbar: ${current_commit:0:7} → ${remote_commit:0:7}"

    # Prüfe auf lokale Änderungen
    if ! git -C "$repo_path" diff --quiet || ! git -C "$repo_path" diff --cached --quiet; then
        _log ERROR "Lokale Änderungen vorhanden - Update abgebrochen"
        _log INFO "Committe oder stashe deine Änderungen zuerst"
        return 1
    fi

    if [[ "$UPDATE_DRY_RUN" == "1" ]]; then
        _log INFO "[DRY-RUN] Würde git pull durchführen"
        return 0
    fi

    # Pull durchführen
    _log INFO "Aktualisiere Repository..."

    if git -C "$repo_path" pull origin "$branch" --quiet; then
        _log SUCCESS "Repository erfolgreich aktualisiert"
        _log INFO "Script wird neu gestartet..."
        exec "$script_path" ${_AU_ORIG_ARGS[@]+"${_AU_ORIG_ARGS[@]}"}
    else
        _log ERROR "Git pull fehlgeschlagen"
        return 1
    fi
}

# ==========================================
# DIRECT DOWNLOAD UPDATE MODE
# ==========================================

# Issue #6: Neustart-Deckel. AU_RESTART_COUNT wird vor jedem Neustart erhoeht und
# an den neuen Prozess vererbt; ab UPDATE_MAX_RESTARTS (Standard 3) wird nicht mehr
# installiert/neu gestartet. Unlesbarer Zaehler = Deckel erreicht (fail-closed).
_au_restart_guard() {
    local max="${UPDATE_MAX_RESTARTS:-3}" count="${AU_RESTART_COUNT:-0}"
    if ! [[ "$count" =~ ^[0-9]+$ && "$max" =~ ^[0-9]+$ ]] || [[ "$count" -ge "$max" ]]; then
        _log ERROR "Neustart-Deckel erreicht (AU_RESTART_COUNT='$count', max $max) — Update abgebrochen, kein Neustart"
        return 1
    fi
    return 0
}

# Issue #6: Version des heruntergeladenen Skripts gegen die laufende pruefen.
# Rueckgabe: 0 = Download ist nachweislich neuer (installieren + neu starten),
#            10 = gleich oder aelter (nichts tun, kein Fehler),
#            1 = Version nicht bestimmbar (Fehler, nichts installieren).
_au_check_downloaded_version() {
    local file="$1" cur="${SCRIPT_VERSION:-}" new cmp
    new=$(grep -m1 '^SCRIPT_VERSION=' "$file" | cut -d'"' -f2 | tr -d "'")
    if [[ -z "$new" || -z "$cur" ]]; then
        _log ERROR "Version nicht bestimmbar (lokal '${cur:-<leer>}', Download '${new:-<leer>}') — kein Update, kein Neustart" >&2
        return 1
    fi
    cmp=0
    _compare_versions "$cur" "$new" || cmp=$?
    case "$cmp" in
        1) return 0 ;;
        0) _log SUCCESS "Script ist bereits auf dem neuesten Stand ($cur)"; return 10 ;;
        2) _log WARN "Lokale Version ($cur) ist neuer als Download ($new)"; return 10 ;;
        *) _log ERROR "Version nicht lesbar (lokal '$cur', Download '$new') — kein Update, kein Neustart" >&2; return 1 ;;
    esac
}

_update_direct_download() {
    _log DEBUG "Starte Direct Download Update-Modus"

    # Dependencies prüfen
    if ! _check_dependencies curl; then
        return 1
    fi

    # Konfiguration
    local download_url="${UPDATE_DOWNLOAD_URL:-}"
    local version_url="${UPDATE_VERSION_URL:-}"

    if [[ -z "$download_url" ]]; then
        _log ERROR "UPDATE_DOWNLOAD_URL muss gesetzt sein"
        return 1
    fi

    _log DEBUG "Download URL: $download_url"

    # Wenn Version-URL angegeben, erst Version prüfen
    if [[ -n "$version_url" ]]; then
        _log INFO "Prüfe Remote-Version..."

        local remote_version
        # -f: sonst wird ein HTTP-Fehler-Body ("429: Too Many Requests") zur
        # "Remote-Version" und triggert ein Pseudo-Update.
        remote_version=$(curl -fsS --max-time "$UPDATE_TIMEOUT" "$version_url" 2>/dev/null | tr -d '"\n ')

        if [[ -n "$remote_version" ]]; then
            local current_version="${SCRIPT_VERSION:-unknown}"
            _log DEBUG "Aktuelle Version: $current_version"
            _log DEBUG "Remote-Version: $remote_version"

            _compare_versions "$current_version" "$remote_version"
            local version_cmp=$?

            if [[ $version_cmp -eq 0 ]]; then
                _log SUCCESS "Script ist bereits auf dem neuesten Stand ($current_version)"
                return 0
            elif [[ $version_cmp -eq 2 ]]; then
                _log WARN "Lokale Version ($current_version) ist neuer als Remote ($remote_version)"
                return 0
            elif [[ $version_cmp -eq 3 ]]; then
                _log ERROR "Version nicht lesbar (lokal '$current_version', remote '$remote_version') — Update abgebrochen" >&2
                return 1
            fi

            _log INFO "Update verfügbar: $current_version → $remote_version"
        fi
    else
        _log INFO "Lade Update herunter (keine Versions-Prüfung)..."
    fi

    # Download
    local temp_download="/tmp/auto_update_download_$$"

    if ! _au_fetch "$temp_download" "$download_url"; then
        return 1
    fi

    # Validierung: Ist es ein Shell-Script?
    if ! head -n1 "$temp_download" | grep -q '^#!/.*sh'; then
        _log ERROR "Heruntergeladene Datei ist kein Shell-Script"
        rm -f "$temp_download"
        return 1
    fi

    # Issue #6: nur installieren/neu starten, wenn die Version nachweislich neuer ist.
    local _au_vrc=0
    _au_check_downloaded_version "$temp_download" || _au_vrc=$?
    if [[ $_au_vrc -ne 0 ]]; then
        rm -f "$temp_download"
        [[ $_au_vrc -eq 10 ]] && return 0
        return 1
    fi
    if ! _au_restart_guard; then
        rm -f "$temp_download"
        return 1
    fi

    # Script ersetzen
    if ! _self_replace "$0" "$(cat "$temp_download")"; then
        rm -f "$temp_download"
        return 1
    fi

    rm -f "$temp_download"

    _log SUCCESS "Update abgeschlossen"
    _log INFO "Script wird neu gestartet..."

    if [[ "$UPDATE_DRY_RUN" != "1" ]]; then
        export AU_RESTART_COUNT=$(( ${AU_RESTART_COUNT:-0} + 1 ))
        exec "$0" ${_AU_ORIG_ARGS[@]+"${_AU_ORIG_ARGS[@]}"}
    fi

    return 0
}

# ==========================================
# MAIN ENTRY POINT
# ==========================================

_auto_update_main() {
    local mode="$1"
    shift
    # Original-Argumente des Scripts fuer den Neustart nach dem Update.
    # Aeltere Bootstraps uebergeben keine — dann Neustart ohne Argumente wie bisher.
    _AU_ORIG_ARGS=("$@")

    _log DEBUG "Auto-Update Engine gestartet (Modus: $mode)"

    # Cache-Verzeichnis erstellen
    mkdir -p "$UPDATE_CACHE_DIR"

    case "$mode" in
        github_release)
            _update_github_release
            ;;
        git_pull)
            _update_git_pull
            ;;
        direct_download)
            _update_direct_download
            ;;
        disabled)
            _log DEBUG "Auto-Update ist deaktiviert"
            return 0
            ;;
        *)
            _log ERROR "Unbekannter Update-Modus: $mode"
            _log INFO "Unterstützte Modi: github_release, git_pull, direct_download, disabled"
            return 1
            ;;
    esac
}

# Wenn direkt ausgeführt (nicht gesourced), zeige Hilfe
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "Auto-Update Engine v1.0.0"
    echo ""
    echo "Diese Datei ist zum Sourcing in andere Scripts gedacht."
    echo "Verwendung:"
    echo "  source auto_update_engine.sh"
    echo "  _auto_update_main <mode>"
    echo ""
    echo "Modi: github_release, git_pull, direct_download, disabled"
    exit 1
fi
