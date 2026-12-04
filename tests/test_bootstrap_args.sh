#!/bin/bash
# Test: Issue #8 — der Fallback-Updater des Bootstraps bekommt die Originalargumente.
# Vorher: `auto_update` rief `_fallback_updater` ohne Argumente auf; deren
# `exec "$0" "$@"` startete das Skript nach dem Update ohne Nutzerparameter.
#
# Kein Netz: Fake-`find` (Cache gilt als abgelaufen) und Fake-`curl` (Engine nicht
# erreichbar) im PATH; `_fallback_updater` wird nach dem Sourcen durch eine
# Aufzeichnung ersetzt. Argumente: mit Leerzeichen, leer, mit Sonderzeichen.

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
    local _Want
    _Want=$'N=4\n[a1]\n[b 2]\n[]\n[c"$d]'
    local _Got
    _Got="$(grep -E '^(N=|\[)' "$_Out")"
    if [[ "$_Got" == "$_Want" ]]; then
        echo "  PASS  $_Label: Fallback bekommt a1|'b 2'|''|'c\"\$d'"
    else
        echo "  FAIL  $_Label: erwartet 4 unveraenderte Argumente, erhalten:"
        sed 's/^/        | /' "$_Out"
        _Fails=$((_Fails + 1))
    fi
}

_Check fallback "$_RepoRoot/bootstrap/bootstrap_with_fallback.sh"

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_bootstrap_args: ALLE GRUEN"
    exit 0
fi
echo "test_bootstrap_args: $_Fails Fall/Faelle fehlgeschlagen"
exit 1
