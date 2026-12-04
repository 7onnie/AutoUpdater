#!/bin/bash
# Test: Issue #6 — Direkt-Download ohne Versions-URL startet endlos neu.
#
# Vorher: ohne UPDATE_VERSION_URL wurde bei jedem Start heruntergeladen, installiert
# und per exec neu gestartet, auch wenn sich nichts geaendert hat — der Neustart
# lief wieder in denselben Updatepfad, die eigentliche Skriptfunktion wurde nie erreicht.
#
# Reines bash, kein Netz: Fake-`curl` im PATH liefert eine Fixture. Der Neustart
# ist gestubbt: eine Funktion `exec` im Skript protokolliert RESTART statt zu starten.
#
# Faelle (je Modul, jeweils OHNE UPDATE_VERSION_URL):
#   a-same     Download hat dieselbe Version  -> kein Neustart, nicht installiert, rc 0
#   b-nover    Download ohne Version          -> kein Neustart, nicht installiert, rc != 0, Fehlermeldung
#   c-newer    Download ist neuer             -> genau 1 Neustart, installiert, rc 0, Zaehler = 1
#   d-cap      Neustart-Zaehler am Deckel     -> kein Neustart, nicht installiert, rc != 0
#   e-older    Download ist aelter            -> kein Neustart, nicht installiert, rc 0
#   f-urlsame  MIT Versions-URL (neuer), Download traegt aber alte Version
#                                             -> kein Neustart, nicht installiert, rc 0

_RepoRoot="$(cd "$(dirname "$0")/.." && pwd)"
_Base="$(cd "${TMPDIR:-/tmp}" && pwd -P)/au_restart_$$"
_Fails=0
_Total=0

mkdir -p "$_Base/bin"

cat > "$_Base/bin/curl" <<'FAKE'
#!/bin/bash
out="" fmt="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) fmt="$2"; shift 2 ;;
        -H|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
if [[ "$url" == *version* ]]; then
    body="$FAKE_VERSION"
else
    body="$(cat "$FAKE_GOOD_FILE")"
fi
if [[ -n "$out" ]]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
[[ "$fmt" == *http_code* ]] && printf '200'
exit 0
FAKE
chmod +x "$_Base/bin/curl"

_Check() {
    _Total=$((_Total + 1))
    if [[ "$1" == "0" ]]; then
        echo "  PASS  $2"
    else
        echo "  FAIL  $2"
        [[ -n "$3" && -f "$3" ]] && sed 's/^/        | /' "$3"
        _Fails=$((_Fails + 1))
    fi
}

_DIRECT_CFG='export UPDATE_DOWNLOAD_URL="https://fake.example/script.sh"'
_TARGETS=(
    "engine-direct|lib/auto_update_engine.sh|$_DIRECT_CFG; _auto_update_main direct_download"
    "standalone-direct|standalone/auto_update_standalone.sh|$_DIRECT_CFG; UPDATE_MODE=direct_download; auto_update"
    "direct_only|lib/auto_update_direct_only.sh|$_DIRECT_CFG; auto_update_direct"
)

_RunCase() {
    # _RunCase <label> <modul> <aufruf> <fall> <remote-skript> <version-url 0|1> <vorbelegter Zaehler|''>
    local _Label="$1" _Mod="$2" _Call="$3" _Case="$4" _Remote="$5" _VUrl="$6" _Pre="$7"
    local _W="$_Base/$_Label-$_Case"
    mkdir -p "$_W/cache"
    printf '%b\n' "$_Remote" > "$_W/remote.sh"
    {
        echo '#!/bin/bash'
        echo 'SCRIPT_VERSION="1.0.0"'
        echo "UPDATE_CACHE_DIR=\"$_W/cache\""
        echo "UPDATE_BACKUP=0"
        # Neustart-Stub: protokolliert statt zu starten (ein echter exec liefe in die Schleife).
        echo "exec() { echo \"RESTART:\${AU_RESTART_COUNT:-}\" >> \"$_W/restarts.txt\"; return 0; }"
        echo "source \"$_RepoRoot/$_Mod\""
        [[ "$_VUrl" == "1" ]] && echo 'export UPDATE_VERSION_URL="https://fake.example/version"'
        echo "$_Call"' || exit $?'
        echo 'echo "OLD_RAN"'
    } > "$_W/skript.sh"
    chmod 755 "$_W/skript.sh"
    cp "$_W/skript.sh" "$_W/skript.orig"
    : > "$_W/restarts.txt"

    if [[ -n "$_Pre" ]]; then export AU_RESTART_COUNT="$_Pre"; else unset AU_RESTART_COUNT; fi
    PATH="$_Base/bin:$PATH" FAKE_GOOD_FILE="$_W/remote.sh" FAKE_VERSION='"2.0.0"' \
        "$_W/skript.sh" >"$_W/out.txt" 2>"$_W/err.txt"
    local _Rc=$?
    unset AU_RESTART_COUNT
    cat "$_W/err.txt" >> "$_W/out.txt"

    local _Tag="[$_Label] $_Case"
    local _Restarts
    _Restarts=$(grep -c '^RESTART' "$_W/restarts.txt")
    local _Unchanged=1
    cmp -s "$_W/skript.sh" "$_W/skript.orig" && _Unchanged=0

    case "$_Case" in
        a-same|e-older|f-urlsame)
            [[ "$_Restarts" == "0" ]]; _Check $? "$_Tag: kein Neustart ($_Restarts)" "$_W/out.txt"
            [[ "$_Unchanged" == "0" ]]; _Check $? "$_Tag: Skript nicht neu installiert"
            [[ $_Rc -eq 0 ]]; _Check $? "$_Tag: Exitcode 0 (war $_Rc)" "$_W/out.txt"
            ;;
        b-nover|d-cap)
            [[ "$_Restarts" == "0" ]]; _Check $? "$_Tag: kein Neustart ($_Restarts)" "$_W/out.txt"
            [[ "$_Unchanged" == "0" ]]; _Check $? "$_Tag: Skript nicht installiert"
            [[ $_Rc -ne 0 ]]; _Check $? "$_Tag: Exitcode != 0 (war $_Rc)" "$_W/out.txt"
            grep -q '❌' "$_W/out.txt"; _Check $? "$_Tag: klare Fehlermeldung"
            ! grep -q 'OLD_RAN' "$_W/out.txt"; _Check $? "$_Tag: Skriptfunktion lief nicht weiter"
            ;;
        c-newer)
            [[ "$_Restarts" == "1" ]]; _Check $? "$_Tag: genau 1 Neustart ($_Restarts)" "$_W/out.txt"
            [[ "$_Unchanged" == "1" ]]; _Check $? "$_Tag: neues Skript installiert"
            [[ $_Rc -eq 0 ]]; _Check $? "$_Tag: Exitcode 0 (war $_Rc)" "$_W/out.txt"
            [[ "$(head -n1 "$_W/restarts.txt")" == "RESTART:1" ]]
            _Check $? "$_Tag: Neustart-Zaehler = 1 im Neustart ('$(head -n1 "$_W/restarts.txt")')"
            ;;
    esac
}

_New=$'#!/bin/bash\nSCRIPT_VERSION="2.0.0"\necho NEW_RAN'
_Same=$'#!/bin/bash\nSCRIPT_VERSION="1.0.0"\necho NEW_RAN'
_NoVer=$'#!/bin/bash\necho NEW_RAN'
_Old=$'#!/bin/bash\nSCRIPT_VERSION="0.9.0"\necho NEW_RAN'

for _T in "${_TARGETS[@]}"; do
    _Label="${_T%%|*}"; _Rest="${_T#*|}"
    _Mod="${_Rest%%|*}"; _Call="${_Rest#*|}"
    echo "== $_Label ($_Mod)"
    _RunCase "$_Label" "$_Mod" "$_Call" a-same    "$_Same"  0 ""
    _RunCase "$_Label" "$_Mod" "$_Call" b-nover   "$_NoVer" 0 ""
    _RunCase "$_Label" "$_Mod" "$_Call" c-newer   "$_New"   0 ""
    _RunCase "$_Label" "$_Mod" "$_Call" d-cap     "$_New"   0 "3"
    _RunCase "$_Label" "$_Mod" "$_Call" e-older   "$_Old"   0 ""
    _RunCase "$_Label" "$_Mod" "$_Call" f-urlsame "$_Same"  1 ""
done

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_restart_loop: ALLE GRUEN ($_Total Pruefungen)"
    exit 0
fi
echo "test_restart_loop: $_Fails von $_Total Pruefungen fehlgeschlagen"
exit 1
