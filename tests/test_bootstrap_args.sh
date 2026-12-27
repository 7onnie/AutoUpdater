#!/bin/bash
# Test: Issue #8 — der Fallback-Updater des Bootstraps bekommt die Originalargumente.
# Vorher: `auto_update` rief `_fallback_updater` ohne Argumente auf; deren
# `exec "$0" "$@"` startete das Skript nach dem Update ohne Nutzerparameter.
#
# Kein Netz: Fake-`find` (Cache gilt als abgelaufen) und Fake-`curl` (Engine nicht
# erreichbar) im PATH; `_fallback_updater` wird nach dem Sourcen durch eine
# Aufzeichnung ersetzt. Argumente: mit Leerzeichen, leer, mit Sonderzeichen.
#
# Dazu die drei Beispiele, die ein lib/auto_update_*_only.sh laden: dessen exec
# startet mit den Argumenten des Modul-Aufrufs neu. Sie laufen als Kopie neben
# einer Modul-Attrappe, die ihre Argumente aufzeichnet.

_RepoRoot="$(cd "$(dirname "$0")/.." && pwd)"
_Base="$(cd "${TMPDIR:-/tmp}" && pwd -P)/au_bsargs_$$"
_Fails=0
mkdir -p "$_Base/bin"

printf '#!/bin/sh\nexit 0\n' > "$_Base/bin/find"
printf '#!/bin/sh\nexit 22\n' > "$_Base/bin/curl"
chmod +x "$_Base/bin/find" "$_Base/bin/curl"

_Check() {
    # _Check <label> <bootstrap-datei> <fallback-funktion-in-datei: ja>
    local _Label="$1" _File="$2"
    local _Out="$_Base/$_Label.out"
    (
        PATH="$_Base/bin:$PATH"
        UPDATE_MODE=github_release
        source "$_File"
        _fallback_updater() {
            printf 'N=%s\n' "$#"
            local a; for a in "$@"; do printf '[%s]\n' "$a"; done
        }
        auto_update "a1" "b 2" "" 'c"$d' >"$_Out" 2>&1
    )
    _Compare "$_Label" "Fallback" "$_Out"
}

_CheckExample() {
    # _CheckExample <beispiel> <modul> <funktion>
    local _Dir="$_Base/$1"
    mkdir -p "$_Dir/examples" "$_Dir/lib"
    cp "$_RepoRoot/examples/$1.sh" "$_Dir/examples/"
    printf '%s() { printf "N=%%s\\n" "$#"; printf "[%%s]\\n" "$@"; }\n' "$3" > "$_Dir/lib/$2.sh"
    bash "$_Dir/examples/$1.sh" "a1" "b 2" "" 'c"$d' >"$_Dir/out" 2>&1
    _Compare "$1" "Modul" "$_Dir/out"
}

_Compare() {
    # _Compare <label> <empfaenger> <ausgabe>
    local _Label="$1" _Out="$3"
    local _Want
    _Want=$'N=4\n[a1]\n[b 2]\n[]\n[c"$d]'
    local _Got
    _Got="$(grep -E '^(N=|\[)' "$_Out")"
    if [[ "$_Got" == "$_Want" ]]; then
        echo "  PASS  $_Label: $2 bekommt a1|'b 2'|''|'c\"\$d'"
    else
        echo "  FAIL  $_Label: erwartet 4 unveraenderte Argumente, erhalten:"
        sed 's/^/        | /' "$_Out"
        _Fails=$((_Fails + 1))
    fi
}

_Check fallback "$_RepoRoot/bootstrap/bootstrap_with_fallback.sh"
_Check beispiel-fallback "$_RepoRoot/examples/example_bootstrap_fallback.sh"
_CheckExample example_github_release auto_update_github_only auto_update_github
_CheckExample example_git_pull auto_update_git_only auto_update_git
_CheckExample example_direct_download auto_update_direct_only auto_update_direct

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_bootstrap_args: ALLE GRUEN"
    exit 0
fi
echo "test_bootstrap_args: $_Fails Fall/Faelle fehlgeschlagen"
exit 1
