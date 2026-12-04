#!/usr/bin/env bash
# Runs apps/playground/patrol_test/sdk_core_test.dart: the monorepo's conformance script and the
# bundled SDK Core in the SDK's real 0×0 WebView, against a server inside the app. It needs no
# Formbricks server.
#   e2e/flutter/run-sdk-core.sh android [patrol args...]   on the booted emulator
#   e2e/flutter/run-sdk-core.sh ios [patrol args...]       on the simulator `run-journey.sh ios-build` picked
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
export PATROL_ANALYTICS_ENABLED=false
target="patrol_test/sdk_core_test.dart"
simulator_file="${E2E_FLUTTER_STATE_DIR}/simulator"

platform="${1:-}"
shift || true
cd "${E2E_PLAYGROUND_DIR}"
case "${platform}" in
  android)
    patrol test --target "${target}" --no-label "$@"
    ;;
  ios)
    [[ -s "${simulator_file}" ]] || die "run 'e2e/flutter/run-journey.sh ios-build' first"
    patrol test --target "${target}" --device "$(cut -f1 "${simulator_file}")" \
      --ios "$(cut -f2 "${simulator_file}")" --no-label "$@"
    ;;
  *)
    echo "usage: $0 android|ios [patrol args...]" >&2
    exit 2
    ;;
esac
