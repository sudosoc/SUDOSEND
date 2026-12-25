#!/usr/bin/env bash
# One-time setup: native folders, packages, icons, tests.
set -euo pipefail
cd "$(dirname "$0")"
./tool/bootstrap.sh
flutter test

echo
echo "✔ SUDOSEND is ready."
echo "  App:   ./run.sh                 (or: flutter run -d linux)"
echo "  Phone: ./run.sh android"
echo "  CLI:   ./run.sh cli -- --help"
