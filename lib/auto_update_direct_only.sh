#!/bin/bash
# ==========================================
# AUTO-UPDATE ENGINE - DIRECT DOWNLOAD ONLY
# ==========================================
# Version: 1.1.0
# Kompakte Version nur für direkte Downloads
# ==========================================

UPDATE_VERBOSE="${UPDATE_VERBOSE:-0}"
UPDATE_DRY_RUN="${UPDATE_DRY_RUN:-0}"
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
        0) _log SUCCESS "Script ist bereits aktuell ($cur)"; return 10 ;;
        2) _log WARN "Lokale Version ($cur) ist neuer als Download ($new)"; return 10 ;;
        *) _log ERROR "Version nicht lesbar (lokal '$cur', Download '$new') — kein Update, kein Neustart" >&2; return 1 ;;
    esac
}

auto_update_direct() {
    # Dependencies
    command -v curl &> /dev/null || { _log ERROR "curl nicht gefunden"; return 1; }

    # Konfiguration
    local download_url="${UPDATE_DOWNLOAD_URL:-}"
    local version_url="${UPDATE_VERSION_URL:-}"

    [[ -z "$download_url" ]] && _log ERROR "UPDATE_DOWNLOAD_URL erforderlich" && return 1

    _log DEBUG "Download URL: $download_url"

    # Version-Check (optional)
    if [[ -n "$version_url" ]]; then
        _log INFO "Prüfe Remote-Version..."

        local remote_version
        remote_version=$(curl -fsS --max-time "$UPDATE_TIMEOUT" "$version_url" 2>/dev/null | tr -d '"\n ')

        if [[ -n "$remote_version" ]]; then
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
        fi
    else
        _log INFO "Lade Update herunter (keine Versions-Prüfung)..."
    fi

    # Download
    local temp_download="/tmp/auto_update_download_$$"

    _au_fetch "$temp_download" "$download_url" || return 1

    # Validierung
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
    _au_restart_guard || { rm -f "$temp_download"; return 1; }

    # Script ersetzen
    _self_replace "$0" "$(cat "$temp_download")" || { rm -f "$temp_download"; return 1; }
    rm -f "$temp_download"

    _log SUCCESS "Update abgeschlossen"
    _log INFO "Script wird neu gestartet..."

    if [[ "$UPDATE_DRY_RUN" != "1" ]]; then
        export AU_RESTART_COUNT=$(( ${AU_RESTART_COUNT:-0} + 1 ))
        exec "$0" "$@"
    fi
    return 0
}

# Direkter Aufruf
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "Direct Download Update Module v1.0.0"
    echo "Verwendung: source auto_update_direct_only.sh && auto_update_direct"
    exit 1
fi
