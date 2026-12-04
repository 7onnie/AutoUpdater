#!/bin/sh
# Faehrt alle Testskripte aus tests/. Kein bats, keine macOS-Werkzeuge.
# Ein fehlgeschlagenes Testskript bricht den Lauf NICHT ab; am Ende steht die
# Summenzeile "N bestanden / M gescheitert" (je Testskript), rc != 0 sobald eines faellt.
DIR="$(cd "$(dirname "$0")/.." && pwd)"
PASSED=0
FAILED=0
FAILED_NAMES=""

run_test() {
    # run_test <datei> [direkt]
    name="$1"
    if [ "$2" = "direkt" ]; then
        "$DIR/tests/$name"
    else
        bash "$DIR/tests/$name"
    fi
    rc=$?
    if [ "$rc" -eq 0 ]; then
        PASSED=$((PASSED + 1))
    else
        FAILED=$((FAILED + 1))
        FAILED_NAMES="$FAILED_NAMES $name"
        echo "!! $name: rc=$rc"
    fi
}

run_test test_all_modes.sh direkt
run_test test_credential_rotation.sh direkt
run_test test_version_compare.sh
run_test test_relpath_restart.sh
run_test test_cwd_preserved.sh
run_test test_standalone_args.sh
run_test test_install_validation.sh
run_test test_restart_loop.sh
run_test test_dryrun_archive.sh
run_test test_bootstrap_args.sh
run_test test_migrate_installer.sh

echo "=========================================="
[ -n "$FAILED_NAMES" ] && echo "Gefallen:$FAILED_NAMES"
echo "$PASSED bestanden / $FAILED gescheitert"
[ "$FAILED" -eq 0 ]
