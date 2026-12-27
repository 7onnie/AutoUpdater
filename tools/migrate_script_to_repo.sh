#!/bin/bash
# ==========================================
# SCRIPT MIGRATION TOOL
# ==========================================
# Migriert einzelne Scripts aus dem Mono-Repo
# in eigene private GitHub Repositories mit
# automatischen Releases.
#
# Author: Claude Code
# Version: 1.0.0
# Repository: https://github.com/7onnie/AutoUpdater
# ==========================================

set -e  # Exit on error

# ==========================================
# KONFIGURATION
# ==========================================

SCRIPT_VERSION="1.0.0"
GITHUB_USER="7onnie"  # Default GitHub User
DEFAULT_LOCAL_PATH="$HOME/GitHubRepos"
AUTOUPDATER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE_DIR="$AUTOUPDATER_ROOT/templates"

# Farben für Output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ==========================================
# UTILITY FUNKTIONEN
# ==========================================

log_info() {
    echo -e "${BLUE}ℹ️  $*${NC}"
}

log_success() {
    echo -e "${GREEN}✅ $*${NC}"
}

log_warn() {
    echo -e "${YELLOW}⚠️  $*${NC}"
}

log_error() {
    echo -e "${RED}❌ $*${NC}"
}

show_help() {
    cat <<EOF
Script Migration Tool v$SCRIPT_VERSION

Migriert Scripts aus dem Mono-Repo in eigene GitHub Repositories.

VERWENDUNG:
    $0 [OPTIONS]

OPTIONS:
    --script PATH           Pfad zum Script im Mono-Repo (erforderlich)
    --repo-name NAME        GitHub Repository-Name (erforderlich)
    --local-path PATH       Lokaler Clone-Pfad (default: ~/GitHubRepos)
    --private               Private Repository erstellen (default)
    --public                Public Repository erstellen
    --installer-mode        Erstelle zusätzlich Installer-Script für Share (default)
    --no-installer-mode     Deaktiviere Installer-Mode
    --share-token TOKEN     GitHub Token für Installer (erforderlich im Installer-Mode)
    --help                  Diese Hilfe anzeigen

BEISPIEL:
    # CLI-Modus
    $0 \\
      --script ~/ZS_Share/Scripte/Shell/MeinScript.sh \\
      --repo-name mein-script-installer \\
      --private

    # Interaktiver Modus
    $0

VORAUSSETZUNGEN:
    - GitHub authentifiziert (gh auth login)
    - gh CLI installiert (brew install gh)
    - Script muss vorbereitet sein:
      * SCRIPT_VERSION="x.y.z" im Header
      * AutoUpdater Bootstrap eingefügt
      * UPDATE_GITHUB_REPO konfiguriert

DOKUMENTATION:
    Siehe: $AUTOUPDATER_ROOT/docs/SCRIPT_MIGRATION.md

EOF
}

# ==========================================
# VALIDIERUNGS-FUNKTIONEN
# ==========================================

check_dependencies() {
    log_info "Prüfe Dependencies..."

    local missing=0

    if ! command -v gh &> /dev/null; then
        log_error "gh CLI nicht gefunden. Installiere mit: brew install gh"
        missing=1
    fi

    if ! command -v git &> /dev/null; then
        log_error "git nicht gefunden. Installiere mit: brew install git"
        missing=1
    fi

    if ! command -v curl &> /dev/null; then
        log_error "curl nicht gefunden"
        missing=1
    fi

    if [[ $missing -eq 1 ]]; then
        exit 1
    fi

    log_success "Alle Dependencies vorhanden"
}

validate_script() {
    local script_path="$1"

    log_info "Validiere Script: $script_path"

    # Existiert Script?
    if [[ ! -f "$script_path" ]]; then
        log_error "Script nicht gefunden: $script_path"
        exit 1
    fi

    # Ist es eine Shell-Script?
    if ! head -n1 "$script_path" | grep -q '^#!/.*sh'; then
        log_error "Keine Shell-Script Shebang gefunden"
        exit 1
    fi

    # Hat SCRIPT_VERSION?
    if ! grep -q '^SCRIPT_VERSION=' "$script_path"; then
        log_error "SCRIPT_VERSION nicht gefunden im Script"
        log_info "Bitte ändere VERSION= zu SCRIPT_VERSION=\"x.y.z\""
        exit 1
    fi

    # Hat auto_update Funktion?
    if ! grep -q 'auto_update()' "$script_path"; then
        log_warn "auto_update() Funktion nicht gefunden"
        log_info "Bootstrap sollte manuell eingefügt worden sein"
        read -p "Trotzdem fortfahren? [y/N] " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    fi

    log_success "Script-Validierung erfolgreich"
}

extract_version() {
    local script_path="$1"
    grep '^SCRIPT_VERSION=' "$script_path" | head -1 | cut -d'"' -f2 | tr -d "'"
}

validate_github_auth() {
    log_info "Prüfe GitHub Authentifizierung..."

    # Prüfe gh auth status
    if ! gh auth status &>/dev/null; then
        log_error "GitHub Authentifizierung fehlgeschlagen"
        log_info "Bitte authentifiziere dich mit: gh auth login"
        exit 1
    fi

    log_success "GitHub Authentifizierung erfolgreich"
}

check_repo_exists() {
    local repo_name="$1"

    if gh repo view "$GITHUB_USER/$repo_name" &>/dev/null; then
        log_error "Repository existiert bereits: $GITHUB_USER/$repo_name"
        log_info "Wähle einen anderen Namen oder lösche das bestehende Repo"
        exit 1
    fi
}

# ==========================================
# INSTALLER-MODE FUNKTIONEN
# ==========================================

create_installer() {
    local original_script="$1"
    local repo_name="$2"
    local share_token="$3"
    local version="$4"

    log_info "Erstelle Installer-Script..."

    local script_dir=$(dirname "$original_script")
    local script_name=$(basename "$original_script")
    local backup_path="${original_script}.old"
    local installer_path="$original_script"

    # 1. Bestimme Source für Header-Extraktion
    local source_script="$original_script"

    # Falls Backup existiert und original bereits ein Installer ist, nutze Backup
    if [[ -f "$backup_path" ]]; then
        log_warn "Backup existiert bereits: $backup_path"
        # Prüfe ob original ein Installer ist
        if grep -q "INSTALLER SCRIPT (AUTO-GENERATED)" "$original_script"; then
            log_info "Original ist bereits ein Installer, nutze Backup als Quelle"
            source_script="$backup_path"
        fi
    else
        if ! cp "$original_script" "$backup_path"; then
            log_error "Backup konnte nicht angelegt werden: $backup_path"
            # Halbes Backup nicht liegen lassen: der naechste Lauf hielte es fuer gueltig
            rm -f "$backup_path"
            return 1
        fi
        log_success "Original gesichert: $backup_path"
    fi

    # Issue #9: installer_path == original_script wird am Ende ueberschrieben.
    # Der Header wird deshalb aus einer Kopie gelesen und der Installer erst
    # vollstaendig im Temp-Ordner gebaut. Jeder Schreibschritt prueft sich selbst:
    # der Aufruf `create_installer ... ||` schaltet set -e in dieser Funktion ab.
    _INSTALLER_TMP=$(mktemp -d "${TMPDIR:-/tmp}/migrate_src.XXXXXX") || {
        log_error "Temporaerer Ordner konnte nicht angelegt werden"
        return 1
    }
    trap 'rm -rf "$_INSTALLER_TMP"' EXIT
    local previous_target="$_INSTALLER_TMP/vorher"
    local new_installer="$_INSTALLER_TMP/neu"
    if ! cp "$source_script" "$_INSTALLER_TMP/quelle" || ! cp "$installer_path" "$previous_target"; then
        log_error "Quelle konnte nicht kopiert werden: $source_script"
        return 1
    fi
    source_script="$_INSTALLER_TMP/quelle"

    # 2. Header extrahieren (bis zur ersten Funktion oder Hauptlogik)
    local header_end=$(grep -n "^[a-zA-Z_][a-zA-Z0-9_]*() {" "$source_script" | head -1 | cut -d: -f1)
    if [[ -z "$header_end" ]]; then
        header_end=$(grep -n "^# START\|^# Main\|^main()" "$source_script" | head -1 | cut -d: -f1)
    fi
    if [[ -z "$header_end" ]]; then
        header_end=30  # Fallback
    else
        # Die Fundzeile selbst (`name() {`) gehoert nicht mehr zum Header
        header_end=$((header_end - 1))
    fi

    # 3. Installer erstellen
    cat > "$new_installer" <<'INSTALLER_HEADER' || { log_error "Installer-Kopf nicht geschrieben"; return 1; }
#!/bin/bash

# ==========================================
# INSTALLER SCRIPT (AUTO-GENERATED)
# ==========================================
# Dieses Script lädt automatisch die neueste Version
# von GitHub herunter und führt sie aus.
#
# WICHTIG: Dies ist nur der Installer/Downloader!
# Das eigentliche Script wird bei jedem Aufruf
# von GitHub heruntergeladen.
# ==========================================

INSTALLER_HEADER

    # 4. Original-Header hinzufügen (ohne Shebang, ohne alte Version)
    # Ein einzelnes sed statt `sed | grep -v`: die Pipe verschluckt den sed-Fehler
    if ! sed -n '1,'"$header_end"'{1d;/^SCRIPT_VERSION=/!p;}' "$source_script" >> "$new_installer"; then
        log_error "Original-Header konnte nicht uebernommen werden"
        return 1
    fi

    # 5. Auto-Update Konfiguration
    # Prüfe ob DEP-Ordner vorhanden
    local script_basename="${script_name%.*}"
    local archive_config=""

    if [[ -d "$script_dir/DEP" ]]; then
        log_info "DEP-Ordner erkannt, aktiviere Archive-Modus im Installer..."
        archive_config="UPDATE_ASSET_NAME=\"${script_basename}.tar.gz\"
UPDATE_IS_ARCHIVE=1"
    fi

    cat >> "$new_installer" <<INSTALLER_CONFIG || { log_error "Installer-Konfiguration nicht geschrieben"; return 1; }

# ==========================================
# AUTO-UPDATE KONFIGURATION (INSTALLER)
# ==========================================
SCRIPT_VERSION="0.0.0"  # Installer updated IMMER
UPDATE_MODE="github_release"
UPDATE_GITHUB_USER="$GITHUB_USER"
UPDATE_GITHUB_REPO="$repo_name"
UPDATE_RELEASE_TAG="latest"
$archive_config
GITHUB_TOKEN="$share_token"  # Token für Private-Repo-Zugriff

# ==========================================
# AUTO-UPDATE BOOTSTRAP
# ==========================================

auto_update() {
    local ENGINE_URL="https://raw.githubusercontent.com/7onnie/AutoUpdater/main/lib/auto_update_engine.sh"
    local CACHE_DIR="/tmp/auto_update_cache"
    local CACHE_FILE="\$CACHE_DIR/engine.sh"
    local CACHE_LIFETIME=1440

    mkdir -p "\$CACHE_DIR" 2>/dev/null

    if [[ -f "\$CACHE_FILE" && -n "\$(find "\$CACHE_FILE" -mmin -"\$CACHE_LIFETIME" 2>/dev/null)" ]]; then
        source "\$CACHE_FILE" && _auto_update_main "\$UPDATE_MODE" "\$@" && return 0
    fi

    if curl -sS --max-time 30 "\$ENGINE_URL" -o "\$CACHE_FILE" 2>/dev/null; then
        source "\$CACHE_FILE" && _auto_update_main "\$UPDATE_MODE" "\$@" && return 0
    else
        echo "⚠️  Auto-Update Engine nicht erreichbar."
        return 1
    fi
}

# ==========================================
# FALLBACK MAIN (wenn Download fehlschlägt)
# ==========================================

main() {
    echo ""
    echo "❌ FEHLER: Installation konnte nicht gestartet werden."
    echo "Grund: Keine Verbindung zu GitHub oder Release nicht gefunden."
    echo "Bitte Internetverbindung prüfen."
    exit 1
}

# START
auto_update "\$@"
main "\$@"
INSTALLER_CONFIG

    if ! bash -n "$new_installer"; then
        log_error "Erzeugter Installer ist kein gueltiges Bash (Header mitten im Block abgeschnitten?)"
        return 1
    fi

    # 6. Ziel erst jetzt ueberschreiben (cat statt mv: Rechte und Symlink bleiben)
    if ! cat "$new_installer" > "$installer_path" || ! chmod +x "$installer_path"; then
        log_error "Installer konnte nicht geschrieben werden: $installer_path"
        if ! cmp -s "$previous_target" "$installer_path" && ! cat "$previous_target" > "$installer_path"; then
            log_error "Zurueckschreiben gescheitert, bisheriger Inhalt liegt hier: $previous_target"
            _INSTALLER_TMP=""  # Kopie behalten, nicht vom EXIT-Trap loeschen lassen
        fi
        return 1
    fi
    rm -rf "$_INSTALLER_TMP"

    log_success "Installer erstellt:"
    echo "  Original (Backup): $backup_path"
    echo "  Installer:         $installer_path"
    echo ""
    log_info "Der Installer liegt im Original-Ordner. Kopiere ihn auf den Share wenn bereit."
}

# ==========================================
# INTERAKTIVER MODUS
# ==========================================

interactive_mode() {
    echo ""
    echo "=========================================="
    echo "  Script Migration - Interaktiver Modus"
    echo "=========================================="
    echo ""

    # Script-Pfad
    read -p "Script-Pfad (vollständig): " SCRIPT_PATH
    SCRIPT_PATH="${SCRIPT_PATH/#\~/$HOME}"  # Expand ~

    # Validiere Script
    validate_script "$SCRIPT_PATH"

    # Extrahiere Script-Name
    local script_name=$(basename "$SCRIPT_PATH")
    local default_repo_name="${script_name%.sh}"

    # Repository-Name
    read -p "Repository-Name [$default_repo_name]: " REPO_NAME
    REPO_NAME="${REPO_NAME:-$default_repo_name}"

    # Private/Public
    read -p "Private Repository? [Y/n]: " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Nn]$ ]]; then
        REPO_VISIBILITY="public"
    else
        REPO_VISIBILITY="private"
    fi

    # Local Path
    read -p "Lokaler Clone-Pfad [$DEFAULT_LOCAL_PATH]: " LOCAL_PATH
    LOCAL_PATH="${LOCAL_PATH:-$DEFAULT_LOCAL_PATH}"
    LOCAL_PATH="${LOCAL_PATH/#\~/$HOME}"  # Expand ~

    # Share Token (nur wenn Installer-Mode aktiv)
    if [[ "$INSTALLER_MODE" == "1" ]]; then
        echo ""
        echo "ℹ️  Installer-Mode ist aktiviert (Script wird als Downloader konfiguriert)"
        echo "ℹ️  Für Private Repos: Gib deinen GitHub Token ein (ghp_...)"
        echo "ℹ️  Dieser Token wird im Installer auf dem Share HARDCODED"
        read -p "GitHub Token für Share-Version [leer lassen für Public Repo]: " SHARE_TOKEN

        if [[ -z "$SHARE_TOKEN" ]] && [[ "$REPO_VISIBILITY" == "private" ]]; then
            log_warn "Private Repo ohne Token: Installer wird nicht funktionieren!"
            read -p "Trotzdem fortfahren? [y/N]: " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                log_info "Abgebrochen"
                exit 0
            fi
        fi
    fi

    echo ""
    echo "Zusammenfassung:"
    echo "  Script:     $SCRIPT_PATH"
    echo "  Repository: $GITHUB_USER/$REPO_NAME"
    echo "  Visibility: $REPO_VISIBILITY"
    echo "  Local:      $LOCAL_PATH/$REPO_NAME"
    if [[ "$INSTALLER_MODE" == "1" ]]; then
        echo "  Mode:       Installer (SCRIPT_VERSION=0.0.0)"
        if [[ -n "$SHARE_TOKEN" ]]; then
            echo "  Share-Token: ✅ Gesetzt (${#SHARE_TOKEN} Zeichen)"
        else
            echo "  Share-Token: ⚠️  Nicht gesetzt (nur für Public Repos OK)"
        fi
    fi
    echo ""

    read -p "Fortfahren? [Y/n]: " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Nn]$ ]]; then
        log_info "Abgebrochen"
        exit 0
    fi
}

# ==========================================
# MIGRATION-FUNKTIONEN
# ==========================================

create_github_repo() {
    local repo_name="$1"
    local visibility="$2"

    log_info "Erstelle GitHub Repository: $GITHUB_USER/$repo_name ($visibility)"

    local visibility_flag="--private"
    if [[ "$visibility" == "public" ]]; then
        visibility_flag="--public"
    fi

    if gh repo create "$repo_name" \
        "$visibility_flag" \
        --description "Auto-migrated from Scripte Mono-Repo" \
        --clone=false; then
        log_success "Repository erstellt"
        return 0
    else
        log_error "Repository-Erstellung fehlgeschlagen"
        exit 1
    fi
}

setup_local_repo() {
    local script_path="$1"
    local repo_name="$2"
    local local_path="$3"

    log_info "Setup lokales Repository..."

    local repo_dir="$local_path/$repo_name"

    # Erstelle Verzeichnis
    mkdir -p "$repo_dir"

    # Kopiere Script
    local script_name=$(basename "$script_path")
    local script_basename="${script_name%.*}"
    cp "$script_path" "$repo_dir/$script_name"

    log_success "Script kopiert nach: $repo_dir/$script_name"

    # Prüfe ob DEP-Ordner vorhanden ist
    local script_dir=$(dirname "$script_path")
    local has_dep=0

    if [[ -d "$script_dir/DEP" ]]; then
        log_info "DEP-Ordner gefunden, kopiere Dependencies..."
        cp -r "$script_dir/DEP" "$repo_dir/"
        has_dep=1
        log_success "DEP-Ordner kopiert"

        # Prüfe ob Script bereits Archive-Konfiguration hat
        if ! grep -q "^UPDATE_ASSET_NAME=" "$repo_dir/$script_name"; then
            log_info "Füge Archive-Konfiguration zum Bootstrap hinzu..."

            # Füge Archive-Konfiguration nach UPDATE_RELEASE_TAG ein
            sed -i.bak '/^UPDATE_RELEASE_TAG=/a\
UPDATE_ASSET_NAME="'"$script_basename"'.tar.gz"\
UPDATE_IS_ARCHIVE=1
' "$repo_dir/$script_name"
            rm -f "$repo_dir/$script_name.bak"

            log_success "Archive-Konfiguration hinzugefügt"
        fi
    fi

    # README erstellen
    cat > "$repo_dir/README.md" <<EOF
# $repo_name

Auto-migrated from Scripte Mono-Repo.

## Installation

\`\`\`bash
# Download latest version
curl -L -o $script_name https://github.com/$GITHUB_USER/$repo_name/releases/latest/download/$script_name
chmod +x $script_name
\`\`\`

## Usage

\`\`\`bash
./$script_name
\`\`\`

## Auto-Update

This script includes AutoUpdater and will automatically check for updates on each run.

## Development

Edit locally and push changes:

\`\`\`bash
cd $repo_dir
vim $script_name
# Change SCRIPT_VERSION="x.y.z"
git add $script_name
git commit -m "Update: Description"
git push
\`\`\`

GitHub Actions will automatically create a release when the version changes.
EOF

    log_success "README erstellt"
}

setup_github_action() {
    local local_path="$1"
    local repo_name="$2"

    log_info "Setup GitHub Action für Auto-Release..."

    local repo_dir="$local_path/$repo_name"
    local workflow_dir="$repo_dir/.github/workflows"

    mkdir -p "$workflow_dir"

    # Kopiere Workflow-Template
    if [[ -f "$TEMPLATE_DIR/github-action-auto-release.yml" ]]; then
        cp "$TEMPLATE_DIR/github-action-auto-release.yml" "$workflow_dir/auto-release.yml"
        log_success "GitHub Action konfiguriert"
    else
        log_error "Workflow-Template nicht gefunden: $TEMPLATE_DIR/github-action-auto-release.yml"
        exit 1
    fi
}

git_init_and_push() {
    local local_path="$1"
    local repo_name="$2"
    local version="$3"

    log_info "Initialisiere Git und pushe..."

    local repo_dir="$local_path/$repo_name"
    local script_name=$(ls "$repo_dir"/*.sh | head -1 | xargs basename)

    cd "$repo_dir"

    # Git init
    git init -b main

    # Git config
    git config user.name "Migration Tool"
    git config user.email "migration@autoupdater.local"

    # Add & Commit
    git add .
    git commit -m "Initial: $script_name v$version

Auto-migrated from Scripte Mono-Repo.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"

    # Add remote
    git remote add origin "https://github.com/$GITHUB_USER/$repo_name.git"

    # Push
    if git push -u origin main; then
        log_success "Code gepusht zu GitHub"
        return 0
    else
        log_error "Git push fehlgeschlagen"
        exit 1
    fi
}

create_initial_release() {
    local repo_name="$1"
    local version="$2"
    local local_path="$3"

    log_info "Erstelle initialen Release: v$version"

    local repo_dir="$local_path/$repo_name"
    local script_name=$(ls "$repo_dir"/*.sh "$repo_dir"/*.command 2>/dev/null | head -1 | xargs basename)
    local script_basename="${script_name%.*}"

    cd "$repo_dir"

    # Erstelle Git Tag
    git tag -a "v$version" -m "Release version $version"
    git push origin "v$version"

    # Prüfe ob DEP-Ordner vorhanden
    local has_dep=0
    local archive_name=""
    local assets="$script_name"

    if [[ -d "$repo_dir/DEP" ]]; then
        log_info "DEP-Ordner gefunden, erstelle Archive..."
        has_dep=1
        archive_name="${script_basename}.tar.gz"

        # Erstelle temporären Build-Ordner
        mkdir -p build

        # Kopiere ALLE Scripts (.sh und .command)
        cp *.sh build/ 2>/dev/null || true
        cp *.command build/ 2>/dev/null || true

        # Kopiere DEP-Ordner
        cp -r DEP build/

        # Erstelle tar.gz Archive
        tar -czf "$archive_name" -C build .
        rm -rf build

        log_success "Archive erstellt: $archive_name"

        # Ermittle alle Script-Assets für Upload
        local all_scripts=$(ls *.sh *.command 2>/dev/null | tr '\n' ' ')
        assets="$archive_name $all_scripts"
    fi

    # Erstelle Release Notes
    cat > /tmp/release_notes.md <<EOF
# Initial Release v$version

Auto-migrated from Scripte Mono-Repo.

## Installation

EOF

    if [[ $has_dep -eq 1 ]]; then
        cat >> /tmp/release_notes.md <<EOF
### With Dependencies (Recommended)

\`\`\`bash
# Download and extract archive with DEP folder
curl -L -o $archive_name https://github.com/$GITHUB_USER/$repo_name/releases/download/v$version/$archive_name
tar -xzf $archive_name
chmod +x $script_name

# Run
./$script_name
\`\`\`

### Script Only (without dependencies)

\`\`\`bash
curl -L -o $script_name https://github.com/$GITHUB_USER/$repo_name/releases/download/v$version/$script_name
chmod +x $script_name
\`\`\`

**Note:** This release includes a DEP folder with dependencies. For full functionality, use the archive download.

EOF
    else
        cat >> /tmp/release_notes.md <<EOF
\`\`\`bash
curl -L -o $script_name https://github.com/$GITHUB_USER/$repo_name/releases/download/v$version/$script_name
chmod +x $script_name
\`\`\`

EOF
    fi

    cat >> /tmp/release_notes.md <<EOF
## Features

- AutoUpdater integrated
- Automatic version checking
- Self-updating on new releases

## Usage

\`\`\`bash
./$script_name
\`\`\`
EOF

    # Erstelle Release mit Assets
    if gh release create "v$version" \
        --title "$script_basename v$version" \
        --notes-file /tmp/release_notes.md \
        $assets; then
        log_success "Release v$version erstellt"
        rm -f /tmp/release_notes.md
        return 0
    else
        log_error "Release-Erstellung fehlgeschlagen"
        exit 1
    fi
}

# ==========================================
# STATUS-REPORT
# ==========================================

show_status_report() {
    local repo_name="$1"
    local version="$2"
    local local_path="$3"

    local script_name=$(ls "$local_path/$repo_name"/*.sh 2>/dev/null | head -1 | xargs basename)
    if [[ -z "$script_name" ]]; then
        script_name=$(ls "$local_path/$repo_name"/*.command 2>/dev/null | head -1 | xargs basename)
    fi

    echo ""
    echo "=========================================="
    echo "✅ Migration erfolgreich!"
    echo "=========================================="
    echo ""
    echo "Repository:  https://github.com/$GITHUB_USER/$repo_name"
    echo "Release:     https://github.com/$GITHUB_USER/$repo_name/releases/tag/v$version"
    echo "Local:       $local_path/$repo_name"
    echo ""

    if [[ "$INSTALLER_MODE" == "1" ]]; then
        # Installer-Mode Status
        echo "Installer-Mode:"
        echo "  Original (Backup):  ${SCRIPT_PATH}.old"
        echo "  Installer:          ${SCRIPT_PATH}"
        echo "  GitHub (Echtes):    $local_path/$repo_name/$script_name"
        echo ""
        echo "Nächste Schritte:"
        echo ""
        echo "1. Kopiere Installer auf Share:"
        echo "   cp ${SCRIPT_PATH} /Volumes/ZS_Share/Scripts/$(basename $SCRIPT_PATH)"
        echo ""
        echo "2. Echtes Script entwickeln:"
        echo "   open -a \"Sublime Merge\" $local_path/$repo_name"
        echo "   vim $local_path/$repo_name/$script_name"
        echo ""
        echo "3. Bei Änderungen: SCRIPT_VERSION bumpen, commit, push"
        echo "   → GitHub Action erstellt automatisch neuen Release"
        echo ""
        echo "4. Installer auf Share lädt IMMER neueste Version von GitHub!"
        echo ""
    else
        # Normal-Mode Status
        echo "Nächste Schritte:"
        echo ""
        echo "1. Token für Internal Share setzen:"
        echo "   cd $local_path/$repo_name"
        echo "   vim $script_name"
        echo "   # Ändere: GITHUB_TOKEN=\"your_token_here\""
        echo "   cp $script_name /Volumes/ZS_Share/Scripts/$script_name"
        echo ""
        echo "2. Öffne in SublimeMerge:"
        echo "   open -a \"Sublime Merge\" $local_path/$repo_name"
        echo ""
        echo "3. Editiere Script:"
        echo "   vim $local_path/$repo_name/$script_name"
        echo "   # Ändere SCRIPT_VERSION=\"x.y.z\" für neues Feature"
        echo ""
        echo "4. Commit & Push:"
        echo "   git add $script_name"
        echo "   git commit -m \"Update: Feature X\""
        echo "   git push"
        echo ""
        echo "5. GitHub Action erstellt automatisch Release v{neue_version}!"
        echo ""
    fi

    echo "=========================================="
}

# ==========================================
# MAIN
# ==========================================

main() {
    # Parse CLI-Argumente
    while [[ $# -gt 0 ]]; do
        case $1 in
            --script)
                SCRIPT_PATH="$2"
                shift 2
                ;;
            --repo-name)
                REPO_NAME="$2"
                shift 2
                ;;
            --local-path)
                LOCAL_PATH="$2"
                shift 2
                ;;
            --private)
                REPO_VISIBILITY="private"
                shift
                ;;
            --public)
                REPO_VISIBILITY="public"
                shift
                ;;
            --installer-mode)
                INSTALLER_MODE="1"
                shift
                ;;
            --no-installer-mode)
                INSTALLER_MODE="0"
                shift
                ;;
            --share-token)
                SHARE_TOKEN="$2"
                shift 2
                ;;
            --help)
                show_help
                exit 0
                ;;
            *)
                log_error "Unbekannte Option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Defaults setzen
    LOCAL_PATH="${LOCAL_PATH:-$DEFAULT_LOCAL_PATH}"
    REPO_VISIBILITY="${REPO_VISIBILITY:-private}"
    INSTALLER_MODE="${INSTALLER_MODE:-1}"  # Default: Installer-Mode AN

    echo ""
    echo "=========================================="
    echo "  Script Migration Tool v$SCRIPT_VERSION"
    echo "=========================================="
    echo ""

    # Check dependencies
    check_dependencies

    # Interaktiver Modus wenn keine Parameter
    if [[ -z "$SCRIPT_PATH" || -z "$REPO_NAME" ]]; then
        interactive_mode
    else
        # CLI-Modus: Validiere Input
        validate_script "$SCRIPT_PATH"
    fi

    # Validate GitHub Auth
    validate_github_auth

    # Check if repo exists
    check_repo_exists "$REPO_NAME"

    # Extract Version
    VERSION=$(extract_version "$SCRIPT_PATH")
    if [[ -z "$VERSION" ]]; then
        log_error "Konnte SCRIPT_VERSION nicht extrahieren"
        exit 1
    fi
    log_info "Erkannte Version: $VERSION"

    # Validate Installer-Mode requirements
    if [[ "$INSTALLER_MODE" == "1" ]] && [[ -z "$SHARE_TOKEN" ]]; then
        log_error "Installer-Mode ist aktiviert, aber --share-token fehlt"
        log_info "Entweder: --share-token TOKEN angeben"
        log_info "Oder: --no-installer-mode nutzen"
        exit 1
    fi

    # Expand ~ in paths
    SCRIPT_PATH="${SCRIPT_PATH/#\~/$HOME}"
    LOCAL_PATH="${LOCAL_PATH/#\~/$HOME}"

    # === MIGRATION START ===

    # 1. Create GitHub Repo
    create_github_repo "$REPO_NAME" "$REPO_VISIBILITY"

    # 2. Setup Local Repo
    setup_local_repo "$SCRIPT_PATH" "$REPO_NAME" "$LOCAL_PATH"

    # 3. Setup GitHub Action
    setup_github_action "$LOCAL_PATH" "$REPO_NAME"

    # 4. Git Init & Push
    git_init_and_push "$LOCAL_PATH" "$REPO_NAME" "$VERSION"

    # 5. Create Initial Release
    create_initial_release "$REPO_NAME" "$VERSION" "$LOCAL_PATH"

    # 6. Installer-Mode (optional)
    if [[ "$INSTALLER_MODE" == "1" ]]; then
        echo ""
        log_info "Installer-Modus aktiviert"

        if [[ -z "$SHARE_TOKEN" ]]; then
            log_error "Installer-Modus benötigt --share-token TOKEN"
            exit 1
        fi

        create_installer "$SCRIPT_PATH" "$REPO_NAME" "$SHARE_TOKEN" "$VERSION" || {
            log_error "Installer-Erzeugung fehlgeschlagen"
            exit 1
        }
    fi

    # === MIGRATION COMPLETE ===

    # Show Status Report
    show_status_report "$REPO_NAME" "$VERSION" "$LOCAL_PATH"

    exit 0
}

# Run main (nicht beim Sourcen, damit Tests einzelne Funktionen aufrufen koennen)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
