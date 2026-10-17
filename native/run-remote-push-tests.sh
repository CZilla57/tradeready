#!/bin/sh
set -eu

# G1, plan §3 12.00b.4: native remote push. Compiles the AppStore closure plus
# the pure push files, so the token save (settings.pushToken, one upsert, only
# on change, exact owner only), the claim re-stamp when the device's owner
# changes and the sign-out token release (checklist §4 risk 3), the gated tap
# routing with its two analytics events, the coordinator's registration rule
# and the token relay all run against the real code. The UIKit half (`NativeRemotePushRegistration.swift`)
# is device-only. Run with TZ=America/Phoenix.
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT_DIR/native/run-appstore-sources-common.sh"
OUTPUT_PATH="${TMPDIR:-/tmp}/tradeready-remote-push-tests"
MODULE_CACHE="${TMPDIR:-/tmp}/tradeready-remote-push-module-cache"

swiftc \
  -D GLOBAL_SEARCH_PURE_TESTS \
  -parse-as-library \
  -module-cache-path "$MODULE_CACHE" \
  $APPSTORE_TEST_SOURCES \
  "$ROOT_DIR/native/TradeReadyNative/Widgets/Shared/WidgetActionQueue.swift" \
  "$ROOT_DIR/native/TradeReadyNative/Intents/NativeIntentURLRouter.swift" \
  "$ROOT_DIR/native/RemotePushTests/main.swift" \
  -o "$OUTPUT_PATH"

TZ="${TZ:-America/Phoenix}" "$OUTPUT_PATH"
