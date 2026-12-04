#!/bin/bash
# Test: Issue #9 — create_installer liest die Quelle aus einer unveraenderlichen Kopie.
# Vorher: installer_path == original_script; `cat >` ueberschrieb die Quelle, danach
# las sed den neuen Installer-Header statt der Original-Konfiguration.
#
# Faelle:
#   a-erstlauf   erster Lauf: Original-Header steckt im Installer, .old == Original
#   b-vorhanden  .old existiert, Original ist schon Installer: Header kommt aus .old
#   c-failclosed Quellkopie scheitert: rc != 0, Original unveraendert, kein Temp-Rest

_RepoRoot="$(cd "$(dirname "$0")/.." && pwd)"
_Tool="$_RepoRoot/tools/migrate_script_to_repo.sh"
_Base="$(cd "${TMPDIR:-/tmp}" && pwd -P)/au_migrate_$$"
_Fails=0
mkdir -p "$_Base/bin" "$_Base/tmp"

_Check() {
    # _Check <rc> <text> [logdatei]
    if [[ "$1" == "0" ]]; then
        echo "  PASS  $2"
    else
        echo "  FAIL  $2"
        [[ -n "$3" && -f "$3" ]] && sed 's/^/        | /' "$3"
        _Fails=$((_Fails + 1))
    fi
}

_Orig() {
    printf '%s\n' '#!/bin/bash' 'MEINE_KONFIG="wichtig 42"' 'SCRIPT_VERSION="1.2.3"' \
        '' 'tu_was() {' '    echo hi' '}' 'tu_was'
}

# Funktionen laden, ohne main auszufuehren; set -e des Tools abstellen.
source "$_Tool" >/dev/null 2>&1
set +e
export TMPDIR="$_Base/tmp"

# a) Erstlauf
mkdir -p "$_Base/a"
_Orig > "$_Base/a/s.sh"
create_installer "$_Base/a/s.sh" repo TOKEN123 1.2.3 >"$_Base/a/log" 2>&1
_Rc=$?
_Check "$_Rc" "a-erstlauf: rc=0 (war $_Rc)" "$_Base/a/log"
grep -q 'MEINE_KONFIG="wichtig 42"' "$_Base/a/s.sh"
_Check "$?" "a-erstlauf: Original-Konfiguration steht im Installer" "$_Base/a/s.sh"
grep -q 'INSTALLER SCRIPT (AUTO-GENERATED)' "$_Base/a/s.sh"
_Check "$?" "a-erstlauf: Installer-Kopf vorhanden"
_Orig | cmp -s - "$_Base/a/s.sh.old"
_Check "$?" "a-erstlauf: .old ist das unveraenderte Original"
_Rest="$(ls "$_Base/tmp")"
[[ -z "$_Rest" ]]
_Check "$?" "a-erstlauf: keine Temp-Datei uebrig ('$_Rest')"

# b) .old vorhanden, Original ist bereits Installer
mkdir -p "$_Base/b"
_Orig > "$_Base/b/s.sh.old"
printf '%s\n' '#!/bin/bash' '# INSTALLER SCRIPT (AUTO-GENERATED)' 'ALT=1' > "$_Base/b/s.sh"
create_installer "$_Base/b/s.sh" repo TOKEN123 1.2.3 >"$_Base/b/log" 2>&1
_Rc=$?
_Check "$_Rc" "b-vorhanden: rc=0 (war $_Rc)" "$_Base/b/log"
grep -q 'MEINE_KONFIG="wichtig 42"' "$_Base/b/s.sh"
_Check "$?" "b-vorhanden: Header stammt aus .old" "$_Base/b/s.sh"

# c) fail-closed: Fake-cp scheitert fuer alles ausser der .old-Sicherung
mkdir -p "$_Base/c"
printf '%s\n' '#!/bin/sh' 'for l; do :; done' 'case "$l" in *.old) exec /bin/cp "$@" ;; esac' 'exit 1' > "$_Base/bin/cp"
chmod +x "$_Base/bin/cp"
_Orig > "$_Base/c/s.sh"
_Orig > "$_Base/c/ref.sh"
( PATH="$_Base/bin:$PATH"; create_installer "$_Base/c/s.sh" repo TOKEN123 1.2.3 ) >"$_Base/c/log" 2>&1
_Rc=$?
[[ $_Rc -ne 0 ]]
_Check "$?" "c-failclosed: rc != 0 (war $_Rc)" "$_Base/c/log"
cmp -s "$_Base/c/s.sh" "$_Base/c/ref.sh"
_Check "$?" "c-failclosed: Original unveraendert" "$_Base/c/s.sh"
_Rest="$(ls "$_Base/tmp")"
[[ -z "$_Rest" ]]
_Check "$?" "c-failclosed: keine Temp-Datei uebrig ('$_Rest')"

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_migrate_installer: ALLE GRUEN"
    exit 0
fi
echo "test_migrate_installer: $_Fails Fall/Faelle fehlgeschlagen"
exit 1
