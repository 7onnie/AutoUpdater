#!/bin/bash
# Test: Issue #7 (HTTP-Fehlerantwort wird als Skript installiert) und
#       Issue #4 (Debug-Ausgaben landen im Skriptinhalt).
#
# Reines bash, keine Netzwerkzugriffe: ein Fake-`curl` im PATH liefert lokale
# Fixtures. Jeder Fall laeuft in einem Unterprozess gegen ein "installiertes"
# Skript, das das jeweilige Update-Modul sourced und ein Update anstoesst.
#
# Pflichtfaelle (je Modul):
#   (a) 404/5xx-Body wird NICHT installiert, altes Skript bleibt byte-gleich, rc != 0
#   (b) leere Antwort wird NICHT installiert (altes Skript byte-gleich, rc != 0)
#   (c) bei UPDATE_VERBOSE=1 enthaelt das installierte Skript keine Debug-Zeile
#   (d) Gutfall: das neue Skript wird korrekt installiert und neu gestartet
#   (e) 200 mit Nicht-Skript-Inhalt (HTML) wird NICHT installiert

_RepoRoot="$(cd "$(dirname "$0")/.." && pwd)"
_Base="$(cd "${TMPDIR:-/tmp}" && pwd -P)/au_instval_$$"
_Fails=0
_Total=0

mkdir -p "$_Base/bin"

# ---- Fake curl ---------------------------------------------------------
cat > "$_Base/bin/curl" <<'FAKE'
#!/bin/bash
# Fake-curl: kennt -f, -o, -w '%{http_code}'; Antwort steuert FAKE_ASSET_MODE.
out="" fmt="" fail=0 url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) fmt="$2"; shift 2 ;;
        -H|--max-time) shift 2 ;;
        -[!-]*f*) fail=1; shift ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
code=200
if [[ "$url" == *api.github.com/repos/* ]]; then
    body='{"tag_name":"v2.0.0","assets":[{"name":"script.sh","url":"https://api.github.com/assets/1","browser_download_url":"https://fake.example/script.sh"}]}'
else
    case "${FAKE_ASSET_MODE:-ok}" in
        ok)         body="$(cat "$FAKE_GOOD_FILE")" ;;
        404)        code=404; body="Not Found" ;;
        404shebang) code=404; body=$'#!/bin/sh\necho "Not Found"' ;;
        500)        code=500; body="Internal Server Error" ;;
        empty)      body="" ;;
        html200)    body="<html><body>Rate limit</body></html>" ;;
    esac
fi
if [[ "$fail" == 1 && "$code" -ge 400 ]]; then
    [[ "$fmt" == *http_code* ]] && printf '%s' "$code"
    echo "curl: (22) The requested URL returned error: $code" >&2
    exit 22
fi
if [[ -n "$out" ]]; then
    printf '%s' "$body" > "$out"
else
    printf '%s' "$body"
fi
[[ "$fmt" == *http_code* ]] && printf '%s' "$code"
exit 0
FAKE
chmod +x "$_Base/bin/curl"

# Gutes neues Skript (Release liefert leeres Credential => altes bleibt erhalten).
_Good=$'#!/bin/bash\nSCRIPT_VERSION="2.0.0"\nGITHUB_TOKEN=""\necho "NEW_RAN"'
printf '%s\n' "$_Good" > "$_Base/good.sh"
# Erwartetes Ergebnis nach Token-Preserve (altes Token wird eingesetzt).
_Expected=$'#!/bin/bash\nSCRIPT_VERSION="2.0.0"\nGITHUB_TOKEN="ghp_OLD"\necho "NEW_RAN"'

# ---- Ziele: <Label>|<Modul>|<Aufruf im Skript> ---------------------------
_DIRECT_CFG='export UPDATE_DOWNLOAD_URL="https://fake.example/script.sh"'
_GH_CFG='export UPDATE_GITHUB_USER=u UPDATE_GITHUB_REPO=r UPDATE_ASSET_NAME=script.sh'
_TARGETS=(
    "engine-direct|lib/auto_update_engine.sh|$_DIRECT_CFG; _auto_update_main direct_download"
    "engine-github|lib/auto_update_engine.sh|$_GH_CFG; _auto_update_main github_release"
    "standalone-direct|standalone/auto_update_standalone.sh|$_DIRECT_CFG; UPDATE_MODE=direct_download; auto_update"
    "standalone-github|standalone/auto_update_standalone.sh|$_GH_CFG; UPDATE_MODE=github_release; auto_update"
    "direct_only|lib/auto_update_direct_only.sh|$_DIRECT_CFG; auto_update_direct"
    "github_only|lib/auto_update_github_only.sh|$_GH_CFG; auto_update_github"
)

_Check() {
    # _Check <ok 0|1> <Beschreibung> [Detail-Datei]
    _Total=$((_Total + 1))
    if [[ "$1" == "0" ]]; then
        echo "  PASS  $2"
    else
        echo "  FAIL  $2"
        [[ -n "$3" && -f "$3" ]] && sed 's/^/        | /' "$3"
        _Fails=$((_Fails + 1))
    fi
}

_RunCase() {
    # _RunCase <label> <modul> <aufruf> <fall> <FAKE_ASSET_MODE> <verbose 0|1>
    local _Label="$1" _Mod="$2" _Call="$3" _Case="$4" _Mode="$5" _Verbose="$6"
    local _W="$_Base/$_Label-$_Case"
    mkdir -p "$_W/cache"
    {
        echo '#!/bin/bash'
        echo 'SCRIPT_VERSION="1.0.0"'
        echo 'GITHUB_TOKEN="ghp_OLD"'
        echo "UPDATE_CACHE_DIR=\"$_W/cache\""
        echo "UPDATE_BACKUP=0"
        echo "source \"$_RepoRoot/$_Mod\""
        echo "$_Call"' || exit $?'
        echo 'echo "OLD_RAN"'
    } > "$_W/skript.sh"
    chmod 755 "$_W/skript.sh"
    cp "$_W/skript.sh" "$_W/skript.orig"

    PATH="$_Base/bin:$PATH" FAKE_ASSET_MODE="$_Mode" FAKE_GOOD_FILE="$_Base/good.sh" \
        UPDATE_VERBOSE="$_Verbose" "$_W/skript.sh" >"$_W/out.txt" 2>"$_W/err.txt"
    local _Rc=$?

    local _Tag="[$_Label] $_Case"
    local _Leftover
    _Leftover=$(ls "$_W" | grep -c 'skript.sh.update' )

    case "$_Case" in
        a-*|b-*|e-*)
            cmp -s "$_W/skript.sh" "$_W/skript.orig"; local _Same=$?
            _Check "$_Same" "$_Tag: altes Skript byte-gleich" "$_W/out.txt"
            [[ $_Rc -ne 0 ]]; _Check $? "$_Tag: Exitcode != 0 (war $_Rc)" "$_W/out.txt"
            ! grep -q 'NEW_RAN' "$_W/out.txt"
            _Check $? "$_Tag: kein Neustart als neues Skript"
            [[ "$_Leftover" == "0" ]]; _Check $? "$_Tag: keine Temp-Reste im Zielordner"
            ;;
        c-*)
            local _Dbg
            _Dbg=$(grep -c '🔍' "$_W/skript.sh")
            [[ "$_Dbg" == "0" ]]; _Check $? "$_Tag: installiertes Skript ohne Debug-Zeile ($_Dbg gefunden)"
            [[ "$(head -n1 "$_W/skript.sh")" == '#!/bin/bash' ]]
            _Check $? "$_Tag: erste Zeile ist der Shebang"
            [[ "$(cat "$_W/skript.sh")" == "$_Expected" ]]
            _Check $? "$_Tag: Inhalt exakt wie erwartet" "$_W/skript.sh"
            grep -q '🔍' "$_W/err.txt"
            _Check $? "$_Tag: Debug-Ausgabe ging nach stderr"
            ;;
        d-*)
            [[ "$(cat "$_W/skript.sh")" == "$_Expected" ]]
            _Check $? "$_Tag: neues Skript korrekt installiert (Token erhalten)" "$_W/skript.sh"
            [[ $_Rc -eq 0 ]]; _Check $? "$_Tag: Exitcode 0 (war $_Rc)" "$_W/out.txt"
            grep -q 'NEW_RAN' "$_W/out.txt"; _Check $? "$_Tag: neues Skript lief nach Neustart"
            [[ -x "$_W/skript.sh" ]]; _Check $? "$_Tag: Skript ist ausfuehrbar"
            [[ "$_Leftover" == "0" ]]; _Check $? "$_Tag: keine Temp-Reste im Zielordner"
            ;;
    esac
}

for _T in "${_TARGETS[@]}"; do
    _Label="${_T%%|*}"; _Rest="${_T#*|}"
    _Mod="${_Rest%%|*}"; _Call="${_Rest#*|}"
    echo "== $_Label ($_Mod)"
    _RunCase "$_Label" "$_Mod" "$_Call" a-404        404        0
    _RunCase "$_Label" "$_Mod" "$_Call" a-404shebang 404shebang 0
    _RunCase "$_Label" "$_Mod" "$_Call" a-500        500        0
    _RunCase "$_Label" "$_Mod" "$_Call" b-empty      empty      0
    _RunCase "$_Label" "$_Mod" "$_Call" e-html200    html200    0
    _RunCase "$_Label" "$_Mod" "$_Call" c-debug      ok         1
    _RunCase "$_Label" "$_Mod" "$_Call" d-good       ok         0
done

# Fallback-Updater im Bootstrap: nur die Fehlerfaelle (er kennt kein Token-Preserve).
_Label=fallback; _Mod=bootstrap/bootstrap_with_fallback.sh; _Call="$_GH_CFG; _fallback_updater"
echo "== $_Label ($_Mod)"
_RunCase "$_Label" "$_Mod" "$_Call" a-404        404        0
_RunCase "$_Label" "$_Mod" "$_Call" a-404shebang 404shebang 0
_RunCase "$_Label" "$_Mod" "$_Call" a-500        500        0
_RunCase "$_Label" "$_Mod" "$_Call" b-empty      empty      0
_RunCase "$_Label" "$_Mod" "$_Call" e-html200    html200    0

# ---- Unit: _self_replace direkt (leerer / kopfloser Inhalt) -----------------
for _Mod in lib/auto_update_engine.sh lib/auto_update_github_only.sh lib/auto_update_direct_only.sh standalone/auto_update_standalone.sh; do
    echo "== _self_replace ($_Mod)"
    _W="$_Base/unit-$(basename "$_Mod")"
    mkdir -p "$_W"
    for _Bad in "" "Not Found" "<html>x</html>"; do
        printf '#!/bin/bash\necho OLD\n' > "$_W/s.sh"
        cp "$_W/s.sh" "$_W/s.orig"
        (
            UPDATE_BACKUP=0
            source "$_RepoRoot/$_Mod"
            _self_replace "$_W/s.sh" "$_Bad"
        ) >/dev/null 2>&1
        _Rc=$?
        cmp -s "$_W/s.sh" "$_W/s.orig"; _Same=$?
        _Check "$_Same" "[$_Mod] Inhalt '${_Bad:-<leer>}' nicht installiert (rc=$_Rc), Altskript byte-gleich"
        [[ $_Rc -ne 0 ]]; _Check $? "[$_Mod] Inhalt '${_Bad:-<leer>}': Rueckgabe != 0"
    done
done

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_install_validation: ALLE GRUEN ($_Total Pruefungen)"
    exit 0
fi
echo "test_install_validation: $_Fails von $_Total Pruefungen fehlgeschlagen"
exit 1
