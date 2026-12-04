#!/bin/bash
# Test: Issue #5 — ein Dry-Run (UPDATE_DRY_RUN=1) darf bei Archiv-Updates
#       NICHTS schreiben: weder DEP/ noch zusaetzliche Skripte aus dem Archiv.
#
# Reines bash, kein Netz: Fake-`curl` liefert Release-JSON und ein echtes tar.gz.
# Je Modul: Zielverzeichnis mit Altbestand (mtime auf 2020 gesetzt). Vorher/nachher
# wird je Datei sha256sum + mtime festgehalten und die Dateiliste verglichen.
#   (a) Dry-Run: Schnappschuss identisch, rc 0, kein Neustart
#   (b) UPDATE_DRY_RUN unklar (nicht 0/1, z.B. "ja"): ebenfalls nichts schreiben (fail-closed)
#   (c) Normallauf: DEP und Zusatzskripte werden weiterhin installiert (Gegenprobe)

_RepoRoot="$(cd "$(dirname "$0")/.." && pwd)"
_Base="$(cd "${TMPDIR:-/tmp}" && pwd -P)/au_dryrun_$$"
_Fails=0
_Total=0

mkdir -p "$_Base/bin" "$_Base/rel/DEP"

cat > "$_Base/bin/curl" <<'FAKE'
#!/bin/bash
out="" url="" fmt=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) fmt="$2"; shift 2 ;;
        -H|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
if [[ "$url" == *api.github.com/repos/* ]]; then
    printf '%s' '{"tag_name":"v2.0.0","assets":[{"name":"rel.tar.gz","url":"https://fake.example/rel.tar.gz","browser_download_url":"https://fake.example/rel.tar.gz"}]}'
    exit 0
fi
if [[ -n "$out" ]]; then cp "$FAKE_TARBALL" "$out"; else cat "$FAKE_TARBALL"; fi
[[ "$fmt" == *http_code* ]] && printf '200'
exit 0
FAKE
chmod +x "$_Base/bin/curl"

# Release-Archiv: Hauptskript + Zusatzskripte + DEP
printf '#!/bin/bash\nSCRIPT_VERSION="2.0.0"\necho "NEW_RAN"\n' > "$_Base/rel/skript.sh"
# (find waehlt das "Hauptskript" dateisystemabhaengig; daher drucken alle NEW_RAN)
printf '#!/bin/bash\nSCRIPT_VERSION="2.0.0"\necho "NEW_RAN" # NEW_EXTRA\n' > "$_Base/rel/extra.sh"
printf '#!/bin/bash\nSCRIPT_VERSION="2.0.0"\necho "NEW_RAN" # NEW_UNINSTALL\n' > "$_Base/rel/uninstall.sh"
printf 'NEW_DEP\n' > "$_Base/rel/DEP/lib.txt"
printf 'NEW_DEP2\n' > "$_Base/rel/DEP/neu.txt"
tar -czf "$_Base/rel.tar.gz" -C "$_Base/rel" skript.sh extra.sh uninstall.sh DEP

_GH_CFG='export UPDATE_GITHUB_USER=u UPDATE_GITHUB_REPO=r UPDATE_ASSET_NAME=rel.tar.gz'
_TARGETS=(
    "engine|lib/auto_update_engine.sh|$_GH_CFG; _auto_update_main github_release"
    "standalone|standalone/auto_update_standalone.sh|$_GH_CFG; UPDATE_MODE=github_release; auto_update"
    "github_only|lib/auto_update_github_only.sh|$_GH_CFG; auto_update_github"
)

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

_Snap() {
    # _Snap <verzeichnis> : je Datei Pfad, sha256, mtime (Sekunden), sortiert
    local _D="$1" _F
    while IFS= read -r _F; do
        printf '%s %s %s\n' "${_F#$_D/}" "$(sha256sum "$_F" | cut -d' ' -f1)" "$(stat -c %Y "$_F")"
    done < <(find "$_D" -type f | sort)
}

_RunCase() {
    # _RunCase <label> <modul> <aufruf> <fall> <UPDATE_DRY_RUN-Wert>
    local _Label="$1" _Mod="$2" _Call="$3" _Case="$4" _Dry="$5"
    local _W="$_Base/$_Label-$_Case"
    mkdir -p "$_W/inst/DEP" "$_W/cache"
    {
        echo '#!/bin/bash'
        echo 'SCRIPT_VERSION="1.0.0"'
        echo "UPDATE_CACHE_DIR=\"$_W/cache\""
        echo "UPDATE_BACKUP=0"
        echo "source \"$_RepoRoot/$_Mod\""
        echo "$_Call"' || exit $?'
        echo 'echo "OLD_RAN"'
    } > "$_W/inst/skript.sh"
    chmod 755 "$_W/inst/skript.sh"
    printf 'OLD_DEP\n' > "$_W/inst/DEP/lib.txt"
    printf '#!/bin/bash\necho OLD_EXTRA\n' > "$_W/inst/extra.sh"
    chmod 755 "$_W/inst/extra.sh"
    touch -d '2020-01-01 00:00:00' "$_W/inst/skript.sh" "$_W/inst/DEP/lib.txt" "$_W/inst/extra.sh" "$_W/inst/DEP" "$_W/inst"
    _Snap "$_W/inst" > "$_W/vorher.txt"

    PATH="$_Base/bin:$PATH" FAKE_TARBALL="$_Base/rel.tar.gz" UPDATE_DRY_RUN="$_Dry" \
        "$_W/inst/skript.sh" >"$_W/out.txt" 2>"$_W/err.txt"
    local _Rc=$?
    _Snap "$_W/inst" > "$_W/nachher.txt"

    local _Tag="[$_Label] $_Case"
    case "$_Case" in
        a-dry|b-unklar)
            diff "$_W/vorher.txt" "$_W/nachher.txt" > "$_W/diff.txt" 2>&1
            _Check $? "$_Tag: je Datei sha256+mtime und Dateiliste unveraendert" "$_W/diff.txt"
            [[ -z "$(find "$_W/inst" -newermt '2021-01-01')" ]]
            _Check $? "$_Tag: kein Eintrag (auch Verzeichnisse) neuer als Ausgangsstand"
            ! grep -q 'NEW_RAN' "$_W/out.txt"; _Check $? "$_Tag: kein Neustart als neues Skript"
            [[ $_Rc -eq 0 ]]; _Check $? "$_Tag: Exitcode (war $_Rc)"
            ;;
        c-live)
            [[ "$(cat "$_W/inst/DEP/lib.txt")" == "NEW_DEP" ]]; _Check $? "$_Tag: DEP/lib.txt aktualisiert"
            [[ -f "$_W/inst/DEP/neu.txt" ]]; _Check $? "$_Tag: DEP/neu.txt neu angelegt"
            grep -q NEW_EXTRA "$_W/inst/extra.sh"; _Check $? "$_Tag: extra.sh aktualisiert"
            [[ -x "$_W/inst/extra.sh" ]]; _Check $? "$_Tag: extra.sh ausfuehrbar"
            grep -q NEW_UNINSTALL "$_W/inst/uninstall.sh" 2>/dev/null; _Check $? "$_Tag: uninstall.sh neu installiert"
            [[ -x "$_W/inst/uninstall.sh" ]]; _Check $? "$_Tag: uninstall.sh ausfuehrbar"
            grep -q 'NEW_RAN' "$_W/out.txt"; _Check $? "$_Tag: Neustart als neues Skript"
            ;;
    esac
}

for _T in "${_TARGETS[@]}"; do
    _Label="${_T%%|*}"; _Rest="${_T#*|}"
    _Mod="${_Rest%%|*}"; _Call="${_Rest#*|}"
    echo "== $_Label ($_Mod)"
    _RunCase "$_Label" "$_Mod" "$_Call" a-dry    1
    _RunCase "$_Label" "$_Mod" "$_Call" b-unklar ja
    _RunCase "$_Label" "$_Mod" "$_Call" c-live   0
done

rm -rf "$_Base"
echo "=========================================="
if [[ $_Fails -eq 0 ]]; then
    echo "test_dryrun_archive: ALLE GRUEN ($_Total Pruefungen)"
    exit 0
fi
echo "test_dryrun_archive: $_Fails von $_Total Pruefungen fehlgeschlagen"
exit 1
