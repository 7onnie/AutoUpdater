#!/bin/bash
# Test: Issue #9 — create_installer liest die Quelle aus einer unveraenderlichen Kopie.
# Vorher: installer_path == original_script; `cat >` ueberschrieb die Quelle, danach
# las sed den neuen Installer-Header statt der Original-Konfiguration.
#
# Faelle:
#   a-erstlauf   erster Lauf: Original-Header steckt im Installer, .old == Original
#   a2-syntax    Installer ist gueltiges bash, die erste Funktion bleibt draussen
#   a3-*         Header laesst sich nicht sauber abschneiden: rc != 0, Original bleibt
#   b-vorhanden  .old existiert, Original ist schon Installer: Header kommt aus .old
#   c-failclosed Quellkopie scheitert: rc != 0, Original unveraendert, kein Temp-Rest
#   c2-backup    Backup bricht halb ab: rc != 0, kein halbes .old bleibt liegen
#   d-*          je ein Schreibschritt scheitert: rc != 0, Ziel unveraendert, kein
#                Temp-Rest, keine Erfolgsmeldung (auch bei `create_installer ... ||`)
#   e-gerettet   auch das Zurueckschreiben scheitert: Kopie bleibt, Pfad steht im Log
#   f-main       main endet bei schreibgeschuetztem Ziel mit rc != 0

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

# a2) Der erzeugte Installer muss lauffaehig sein: die Zeile der ersten Funktion
# gehoert nicht zum Header, sonst bleibt `name() {` offen (Syntaxfehler).
bash -n "$_Base/a/s.sh" 2>"$_Base/a/syntax"
_Check "$?" "a2-syntax: Installer besteht bash -n" "$_Base/a/syntax"
! grep -q '^tu_was()' "$_Base/a/s.sh"
_Check "$?" "a2-syntax: keine Funktion des Originals im Header"
mkdir -p "$_Base/a2"
printf '%s\n' '#!/bin/bash' 'tu_was() {' '    echo hi' '}' > "$_Base/a2/s.sh"
create_installer "$_Base/a2/s.sh" repo TOKEN123 1.2.3 >"$_Base/a2/log" 2>&1
_Rc=$?
[[ $_Rc -eq 0 ]] && ! grep -q '^tu_was()' "$_Base/a2/s.sh"
_Check "$?" "a2-syntax: Funktion direkt nach dem Shebang (rc $_Rc)" "$_Base/a2/log"
[[ "$(grep -c '^#!/bin/bash' "$_Base/a2/s.sh")" == "1" ]]
_Check "$?" "a2-syntax: Shebang des Originals nicht doppelt" "$_Base/a2/s.sh"

# a3) Header endet mitten in einem Block (keine Funktion gefunden, 30-Zeilen-Notnagel):
# lieber abbrechen als einen kaputten Installer ablegen
mkdir -p "$_Base/a3"
{
    echo '#!/bin/bash'
    echo 'if true; then'
    for _Line in $(seq 1 40); do
        echo "    echo $_Line"
    done
    echo 'fi'
} > "$_Base/a3/s.sh"
cp "$_Base/a3/s.sh" "$_Base/a3/ref.sh"
( create_installer "$_Base/a3/s.sh" repo TOKEN123 1.2.3 ) >"$_Base/a3/log" 2>&1
_Rc=$?
[[ $_Rc -ne 0 ]] && cmp -s "$_Base/a3/s.sh" "$_Base/a3/ref.sh"
_Check "$?" "a3-abgeschnitten: rc != 0 (war $_Rc), Original unveraendert" "$_Base/a3/log"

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

# c2) Backup bricht halb geschrieben ab: es darf nicht als gueltiges .old liegen bleiben
printf '%s\n' '#!/bin/sh' 'for l; do :; done' 'echo HALB > "$l"' 'exit 1' > "$_Base/bin/cp"
rm -f "$_Base/c/s.sh.old"
( PATH="$_Base/bin:$PATH"; create_installer "$_Base/c/s.sh" repo TOKEN123 1.2.3 ) >"$_Base/c/log" 2>&1
_Rc=$?
[[ $_Rc -ne 0 && ! -e "$_Base/c/s.sh.old" ]]
_Check "$?" "c2-backup: rc != 0 (war $_Rc), kein halbes .old" "$_Base/c/log"
cmp -s "$_Base/c/s.sh" "$_Base/c/ref.sh"
_Check "$?" "c2-backup: Original unveraendert" "$_Base/c/s.sh"

# d) Jeder Schreibschritt einzeln. Der Aufruf mit `||` (wie in main) schaltet set -e
# in der Funktion ab; jeder Schritt muss seinen Fehler deshalb selbst melden.
_NewFakes() {
    # _NewFakes <ordner>: cat zaehlt seine Aufrufe und scheitert (nach halbem Schreiben)
    # bei den Nummern in $_FAIL_CAT; sed/chmod/mktemp scheitern, wenn $_FAIL_CMD sie nennt.
    mkdir -p "$1"
    cat > "$1/cat" <<'FAKE'
#!/bin/sh
_N=$(($(/bin/cat "$_CAT_COUNT" 2>/dev/null || echo 0) + 1))
echo "$_N" > "$_CAT_COUNT"
case " $_FAIL_CAT " in
    *" $_N "*)
        echo HALB
        exit 1
        ;;
esac
exec /bin/cat "$@"
FAKE
    local _Cmd
    for _Cmd in sed chmod mktemp; do
        {
            echo '#!/bin/sh'
            echo "[ \"\$_FAIL_CMD\" = $_Cmd ] && exit 1"
            echo "exec $(command -v "$_Cmd") \"\$@\""
        } > "$1/$_Cmd"
    done
    chmod +x "$1"/*
}
_NewFakes "$_Base/fake"

_FailCase() {
    # _FailCase <label> <fail-cat-nummern> <fail-cmd> <installer|original>
    local _Dir="$_Base/$1"
    mkdir -p "$_Dir"
    _Orig > "$_Dir/s.sh"
    if [[ "$4" == "installer" ]]; then
        # Ziel ist schon Installer, Header-Quelle ist .old: Ziel != Quelle
        _Orig > "$_Dir/s.sh.old"
        printf '%s\n' '#!/bin/bash' '# INSTALLER SCRIPT (AUTO-GENERATED)' 'ALT=1' > "$_Dir/s.sh"
    fi
    cp "$_Dir/s.sh" "$_Dir/ref.sh"
    (
        set -e
        export _CAT_COUNT="$_Dir/count" _FAIL_CAT="$2" _FAIL_CMD="$3"
        PATH="$_Base/fake:$PATH"
        create_installer "$_Dir/s.sh" repo TOKEN123 1.2.3 || exit 7
    ) >"$_Dir/log" 2>&1
    local _Rc=$?
    [[ $_Rc -eq 7 ]]
    _Check "$?" "$1: Fehler gemeldet (rc $_Rc, erwartet 7)" "$_Dir/log"
    ! grep -q 'Installer erstellt' "$_Dir/log"
    _Check "$?" "$1: keine Erfolgsmeldung"
}

_Unchanged() {
    # _Unchanged <label>
    cmp -s "$_Base/$1/s.sh" "$_Base/$1/ref.sh"
    _Check "$?" "$1: Ziel unveraendert" "$_Base/$1/s.sh"
    local _Rest
    _Rest="$(ls "$_Base/tmp")"
    [[ -z "$_Rest" ]]
    _Check "$?" "$1: keine Temp-Datei uebrig ('$_Rest')"
}

_FailCase d-mktemp "" mktemp original
_Unchanged d-mktemp
_FailCase d-kopf "1" "" original
_Unchanged d-kopf
_FailCase d-header "" sed original
_Unchanged d-header
_FailCase d-konfig "2" "" original
_Unchanged d-konfig
_FailCase d-ziel "3" "" original
_Unchanged d-ziel
_FailCase d-ziel-installer "3" "" installer
_Unchanged d-ziel-installer
_FailCase d-chmod "" chmod original
_Unchanged d-chmod

# e) Ziel halb geschrieben UND Zurueckschreiben scheitert (z.B. Platte voll)
_FailCase e-gerettet "3 4" "" original
_Kept="$(find "$_Base/tmp" -type f -name vorher)"
[[ -n "$_Kept" ]] && cmp -s "$_Kept" "$_Base/e-gerettet/ref.sh"
_Check "$?" "e-gerettet: Kopie des Originals bleibt liegen" "$_Base/e-gerettet/log"
[[ -n "$_Kept" ]] && grep -qF "$_Kept" "$_Base/e-gerettet/log"
_Check "$?" "e-gerettet: Pfad der Kopie steht im Log" "$_Base/e-gerettet/log"
rm -rf "$_Base/tmp"/*

# f) main() mit schreibgeschuetztem Ziel; GitHub-/Git-Schritte sind Attrappen
if [[ "$(id -u)" == "0" ]]; then
    echo "  SKIP  f-main: root umgeht den Schreibschutz"
else
    mkdir -p "$_Base/f-main"
    _Orig > "$_Base/f-main/s.sh"
    cp "$_Base/f-main/s.sh" "$_Base/f-main/ref.sh"
    chmod 444 "$_Base/f-main/s.sh"
    (
        for _Func in check_dependencies validate_script validate_github_auth check_repo_exists \
            create_github_repo setup_local_repo setup_github_action git_init_and_push \
            create_initial_release show_status_report; do
            eval "$_Func() { :; }"
        done
        set -e
        main --script "$_Base/f-main/s.sh" --repo-name repo --share-token TOKEN123
    ) >"$_Base/f-main/log" 2>&1
    _Rc=$?
    [[ $_Rc -ne 0 ]]
    _Check "$?" "f-main: rc != 0 (war $_Rc)" "$_Base/f-main/log"
    ! grep -q 'Installer erstellt' "$_Base/f-main/log"
    _Check "$?" "f-main: keine Erfolgsmeldung"
    _Unchanged f-main
fi

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_migrate_installer: ALLE GRUEN"
    exit 0
fi
echo "test_migrate_installer: $_Fails Fall/Faelle fehlgeschlagen"
exit 1
