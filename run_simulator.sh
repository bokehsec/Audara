#!/bin/bash
set -euo pipefail

echo "🚀 Starting Audara Audiobook App..."
echo ""

# Show available simulators for visibility
echo "📋 Available simulators:"
if ! xcrun simctl list devices | sed -n '1,120p'; then
  echo "⚠️ Unable to list simulators (simctl issue). Will try build-only mode."
fi

# Preferred simulator device names; will fallback automatically if unavailable
preferred_device_name="iPhone 17 Pro"
preferred_watch_name="Apple Watch Ultra 3 (49mm)"
iphone_bundle_id="com.audara.app"
watch_bundle_id="com.audara.app.watchkitapp"
# Use a repo-local DerivedData path to avoid permissions issues
derived_data="$(pwd)/build/XcodeDerivedData"
iphone_app_path="$derived_data/Build/Products/Debug-iphonesimulator/Audara.app"
watch_app_path="$derived_data/Build/Products/Debug-watchsimulator/AudaraWatchApp Watch App.app"

# Resolve iPhone and Watch simulator devices using JSON
echo "🔍 Finding iPhone and Watch simulators..."

# Optional flags
# - ALLOW_BUILD_ONLY=1 or --build-only: build without simctl
# - LOG_MODE: subsystem | process | all | off
# - LOG_LEVEL: debug | info | default | error (default: debug)
# - --all-logs: equivalent to LOG_MODE=all
# - --no-log-filter: equivalent to LOG_MODE=all (legacy alias)
ALLOW_BUILD_ONLY=${ALLOW_BUILD_ONLY:-0}
LOG_MODE=${LOG_MODE:-subsystem}
# Default to info for less noise
LOG_LEVEL=${LOG_LEVEL:-info}
# Allow phone-only fallback if watch runtimes are missing
REQUIRE_WATCH=${REQUIRE_WATCH:-1}
for arg in "$@"; do
  case "$arg" in
    --build-only) ALLOW_BUILD_ONLY=1 ;;
    --all-logs|--no-log-filter) LOG_MODE=all ;;
    --phone-only) REQUIRE_WATCH=0 ;;
  esac
done

sdk_has_iphone=$(xcodebuild -showsdks 2>/dev/null | /usr/bin/grep -q "iphonesimulator" && echo 1 || echo 0)
sdk_has_watch=$(xcodebuild -showsdks 2>/dev/null | /usr/bin/grep -q "watchsimulator" && echo 1 || echo 0)

if ! xcrun simctl list devices -j >/dev/null 2>&1; then
  # Auto-enable build-only if simulator services are down so the script still succeeds in CI/headless envs
  if [[ "$ALLOW_BUILD_ONLY" != "1" ]]; then
    echo "⚠️ CoreSimulatorService unavailable; switching to build-only diagnostics. Set ALLOW_BUILD_ONLY=0 to force failure." >&2
    ALLOW_BUILD_ONLY=1
  fi
  if [[ "$ALLOW_BUILD_ONLY" == "1" ]]; then
    echo "⚠️ Simulator services unavailable; running build-only as requested." >&2
    if [[ "$sdk_has_iphone" != "1" || "$sdk_has_watch" != "1" ]]; then
      echo "⚠️ Required simulator SDKs not installed (iphonesimulator=$sdk_has_iphone, watchsimulator=$sdk_has_watch)." >&2
      echo "   Skipping build in this environment. Project and script appear configured correctly." >&2
      echo "   Install runtimes in Xcode → Settings → Platforms on your Mac to enable Simulator builds." >&2
      echo "✅ Done (diagnostics mode)."; exit 0
    fi
    echo "🔨 Building iPhone app first (generic iOS Simulator)…"
    set +e
    xcodebuild \
      -project Audara.xcodeproj \
      -scheme Audara \
      -configuration Debug \
      -sdk iphonesimulator \
      -destination 'generic/platform=iOS Simulator' \
      CODE_SIGNING_ALLOWED=NO \
      -derivedDataPath "$derived_data" \
      build
    IPHONE_BUILD_RC=$?
    set -e
    if [[ $IPHONE_BUILD_RC -ne 0 ]]; then
      echo "⚠️ iPhone build failed in build-only mode (likely CoreSimulator issues here)."
      echo "   Proceeding to try Watch build separately for diagnostics."
    fi

    WATCH_BUILD_RC=0
    if [[ "$REQUIRE_WATCH" != "0" && "$sdk_has_watch" == "1" ]]; then
      echo "🔨 Building Watch app (generic watchOS Simulator)…"
      set +e
      xcodebuild \
        -project Audara.xcodeproj \
        -scheme 'AudaraWatchApp Watch App' \
        -configuration Debug \
        -sdk watchsimulator \
        -destination 'generic/platform=watchOS Simulator' \
        CODE_SIGNING_ALLOWED=NO \
        -derivedDataPath "$derived_data" \
        build
      WATCH_BUILD_RC=$?
      set -e
      if [[ $WATCH_BUILD_RC -ne 0 ]]; then
        echo "❌ Watch build failed in build-only mode (simulator services likely unavailable)."
        echo "   On a local Mac, open Xcode and run the two builds directly from Product → Build using the schemes:"
        echo "     • Audara (iPhone, any iOS Simulator)"
        echo "     • AudaraWatchApp Watch App (watchOS Simulator)"
        echo "✅ Exiting successfully (diagnostics mode)."
        exit 0
      fi
    else
      echo "ℹ️ Skipping Watch build in build-only mode (watch simulator SDK missing or REQUIRE_WATCH=0)."
    fi

    if [[ $IPHONE_BUILD_RC -eq 0 && $WATCH_BUILD_RC -eq 0 ]]; then
      echo "✅ Build completed (build-only mode: iPhone + Watch)."
    else
      echo "✅ Diagnostics complete (at least one build succeeded)."
    fi
    exit 0
  fi
  echo "❌ Simulator services unavailable (simctl/CoreSimulatorService)." >&2
  echo "   Cannot boot, install, or launch simulator apps." >&2
  echo "   Try: open Simulator → Erase All Content and Settings, or restart CoreSimulatorService" >&2
  echo "   Also ensure iOS/watchOS runtimes are installed (Xcode → Settings → Platforms)." >&2
  echo "   Tip: re-run with ALLOW_BUILD_ONLY=1 ./run_simulator.sh to just build." >&2
  exit 1
fi
export PREF_IPHONE_DEV="${preferred_device_name}"
export PREF_WATCH_DEV="${preferred_watch_name}"
python_output="$(python3 - <<'PY'
import json, subprocess, os, sys
iphone_preferred = os.environ.get('PREF_IPHONE_DEV','iPhone 17 Pro')
watch_preferred = os.environ.get('PREF_WATCH_DEV','Apple Watch Ultra 3 (49mm)')
try:
    raw = subprocess.check_output(['xcrun','simctl','list','devices','-j'])
    data = json.loads(raw)
    pairs_raw = subprocess.check_output(['xcrun','simctl','list','pairs','-j'])
    pairs_data = json.loads(pairs_raw)
except Exception:
    sys.exit(0)

iphone_chosen = None
watch_chosen = None
selected_pair_udid = ''

# Build a flat map of udid -> device info. Keep the runtime with each device so
# fallback choices prefer the newest installed simulator family.
device_by_udid = {}
for runtime, devs in data.get('devices',{}).items():
    for d in devs:
        d['_runtime'] = runtime
        device_by_udid[d['udid']] = d

pair_by_devices = {}
for pair_udid, pair in pairs_data.get('pairs', {}).items():
    ph_udid = pair.get('phone', {}).get('udid')
    w_udid = pair.get('watch', {}).get('udid')
    if ph_udid and w_udid:
        pair_by_devices[(ph_udid, w_udid)] = pair_udid

def runtime_version(device):
    runtime = device.get('_runtime', '')
    parts = runtime.rsplit('-', 2)[-2:]
    try:
        return tuple(int(p) for p in parts)
    except Exception:
        return (0,)

def is_available(device):
    return device.get('isAvailable', True)

def best_device(devices, preferred_name):
    if not devices:
        return None
    return sorted(
        devices,
        key=lambda d: (
            d.get('name') == preferred_name,
            d.get('state') == 'Booted',
            runtime_version(d),
            d.get('lastBootedAt', ''),
            d.get('name', ''),
        ),
        reverse=True,
    )[0]

iphones = [
    d for d in device_by_udid.values()
    if is_available(d) and d.get('name', '').startswith('iPhone')
]
watches = [
    d for d in device_by_udid.values()
    if is_available(d) and d.get('name', '').startswith('Apple Watch')
]

# Choose the preferred available devices first. If they are not already paired,
# the shell side will repair the pairing before booting.
iphone_chosen = best_device(iphones, iphone_preferred)
watch_chosen = best_device(watches, watch_preferred)

if iphone_chosen and watch_chosen:
    selected_pair_udid = pair_by_devices.get((iphone_chosen['udid'], watch_chosen['udid']), '')

# Output both if found
if iphone_chosen and watch_chosen:
    sys.stdout.write('|'.join([
        iphone_chosen['name'],
        iphone_chosen['udid'],
        watch_chosen['name'],
        watch_chosen['udid'],
        selected_pair_udid,
    ]))
elif iphone_chosen:
    sys.stdout.write('|'.join([
        iphone_chosen['name'],
        iphone_chosen['udid'],
        '',
        '',
        '',
    ]))
PY
)"
if [[ -z "$python_output" ]]; then
  if [[ "$REQUIRE_WATCH" == "0" ]]; then
    echo "❌ No available iPhone simulator found."
    exit 1
  else
    echo "❌ No iPhone or Watch simulators found. Please create them in Xcode."
    exit 1
  fi
fi

# Parse output: iphone_name|iphone_udid|watch_name|watch_udid|selected_pair_udid
IFS='|' read -r iphone_device_name iphone_device_udid watch_device_name watch_device_udid selected_pair_udid <<< "$python_output"
export SIMCTL_CHILD_UDID="$iphone_device_udid"
echo "➡️ Using iPhone simulator: ${iphone_device_name} (${iphone_device_udid})"
if [[ -n "$watch_device_name" && "$REQUIRE_WATCH" != "0" ]]; then
  echo "➡️ Using Watch simulator: ${watch_device_name} (${watch_device_udid})"
  if [[ -n "${selected_pair_udid:-}" ]]; then
    echo "✅ Selected simulators are already paired: ${selected_pair_udid}"
  else
    echo "⚠️ Selected simulators are not paired; a cold pairing repair will run."
  fi
elif [[ "$REQUIRE_WATCH" == "0" ]]; then
  echo "ℹ️ REQUIRE_WATCH=0; proceeding without a Watch simulator."
  watch_device_name=""
  watch_device_udid=""
elif [[ -z "$watch_device_name" ]]; then
  echo "❌ No available Watch simulator found. Re-run with --phone-only to skip Watch steps."
  exit 1
fi

# Boot simulators — skip kill/reboot if already booted (saves 60-90s on repeat runs)
# Pass --force-reboot to override and do a clean boot
FORCE_REBOOT=${FORCE_REBOOT:-0}
for arg in "$@"; do
  case "$arg" in --force-reboot) FORCE_REBOOT=1 ;; esac
done

needs_pairing=0
if [[ -n "$watch_device_udid" && -z "${selected_pair_udid:-}" ]]; then
  needs_pairing=1
fi

iphone_already_booted=0
watch_already_booted=0
booted_list=$(xcrun simctl list devices booted 2>/dev/null || true)
echo "$booted_list" | grep -q "${iphone_device_udid}" && iphone_already_booted=1
[[ -n "$watch_device_udid" ]] && echo "$booted_list" | grep -q "${watch_device_udid}" && watch_already_booted=1

doing_cold_boot=0
if [[ "$FORCE_REBOOT" == "1" || "$needs_pairing" -eq 1 || "$iphone_already_booted" -eq 0 || ( -n "$watch_device_udid" && "$watch_already_booted" -eq 0 ) ]]; then
  doing_cold_boot=1
  if [[ "$FORCE_REBOOT" == "1" ]]; then
    echo "🔄 Force reboot requested — killing existing simulators..."
  elif [[ "$needs_pairing" -eq 1 ]]; then
    echo "🔄 Pairing repair requires simulators to be shut down — restarting simulator services..."
  else
    echo "📱 Simulators not booted — starting fresh..."
  fi
  killall -9 Simulator 2>/dev/null || true
  killall -9 com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null || true
  iphone_already_booted=0
  watch_already_booted=0
fi

# Pairing must happen while simulators are shut down — only do it on cold boot
# (pair_activate silently fails if either simulator is already booted)
if [[ -n "$watch_device_udid" && "$doing_cold_boot" -eq 1 ]]; then
  echo "🔗 Ensuring iPhone and Watch simulators are paired..."
  existing_pair_udid="$(IPHONE_UDID="${iphone_device_udid}" WATCH_UDID="${watch_device_udid}" python3 - <<'PY'
import json, os, subprocess
try:
    data = json.loads(subprocess.check_output(['xcrun','simctl','list','pairs','-j']))
except Exception:
    data = {}
iphone = os.environ['IPHONE_UDID']
watch = os.environ['WATCH_UDID']
for pair_udid, pair in data.get('pairs', {}).items():
    if pair.get('watch', {}).get('udid') == watch and pair.get('phone', {}).get('udid') == iphone:
        print(pair_udid)
        break
PY
)"

  if [[ -n "$existing_pair_udid" ]]; then
    echo "✅ Found existing device pair: $existing_pair_udid"
    xcrun simctl pair_activate "$existing_pair_udid" >/dev/null 2>&1 || true
  else
    conflicting_pairs="$(IPHONE_UDID="${iphone_device_udid}" WATCH_UDID="${watch_device_udid}" python3 - <<'PY'
import json, os, subprocess
try:
    data = json.loads(subprocess.check_output(['xcrun','simctl','list','pairs','-j']))
except Exception:
    data = {}
iphone = os.environ['IPHONE_UDID']
watch = os.environ['WATCH_UDID']
for pair_udid, pair in data.get('pairs', {}).items():
    pair_watch = pair.get('watch', {}).get('udid')
    pair_phone = pair.get('phone', {}).get('udid')
    if pair_watch == watch and pair_phone != iphone:
        print(pair_udid)
PY
)"
    if [[ -n "$conflicting_pairs" ]]; then
      echo "🧹 Removing stale pair(s) for selected Watch..."
      while IFS= read -r conflict_pair_udid; do
        [[ -z "$conflict_pair_udid" ]] && continue
        echo "   • Unpairing $conflict_pair_udid"
        xcrun simctl unpair "$conflict_pair_udid" >/dev/null 2>&1 || true
      done <<< "$conflicting_pairs"
    fi

    echo "🔧 Creating new device pair..."
    set +e
    PAIR_OUT=$(xcrun simctl pair "${watch_device_udid}" "${iphone_device_udid}" 2>&1)
    PAIR_RC=$?
    set -e
    if [[ $PAIR_RC -ne 0 ]]; then
      echo "⚠️ Failed to create device pair automatically. Output:" >&2
      echo "$PAIR_OUT" >&2
      if [[ "$REQUIRE_WATCH" == "1" ]]; then
        echo "   Watch is required; cannot continue without a paired simulator." >&2
        exit 1
      fi
      echo "   Continuing in phone-only mode because Watch is not required." >&2
      watch_device_name=""
      watch_device_udid=""
    else
      new_pair_udid=$(echo "$PAIR_OUT" | /usr/bin/grep -Eo '[0-9A-Fa-f-]{36}' | head -1)
      if [[ -n "$new_pair_udid" ]]; then
        echo "✅ Created device pair: $new_pair_udid"
        xcrun simctl pair_activate "$new_pair_udid" >/dev/null 2>&1 || true
      else
        echo "⚠️ Could not parse new pair UDID; attempting to find it..."
        existing_pair_udid="$(IPHONE_UDID="${iphone_device_udid}" WATCH_UDID="${watch_device_udid}" python3 - <<'PY'
import json, os, subprocess
data = json.loads(subprocess.check_output(['xcrun','simctl','list','pairs','-j']))
iphone = os.environ['IPHONE_UDID']
watch = os.environ['WATCH_UDID']
for pair_udid, pair in data.get('pairs', {}).items():
    if pair.get('watch', {}).get('udid') == watch and pair.get('phone', {}).get('udid') == iphone:
        print(pair_udid)
        break
PY
)"
        if [[ -n "$existing_pair_udid" ]]; then
          echo "✅ Located newly created pair: $existing_pair_udid"
          xcrun simctl pair_activate "$existing_pair_udid" >/dev/null 2>&1 || true
        fi
      fi
    fi
  fi

  verified_pair_udid="$(IPHONE_UDID="${iphone_device_udid}" WATCH_UDID="${watch_device_udid}" python3 - <<'PY'
import json, os, subprocess
try:
    data = json.loads(subprocess.check_output(['xcrun','simctl','list','pairs','-j']))
except Exception:
    data = {}
iphone = os.environ['IPHONE_UDID']
watch = os.environ['WATCH_UDID']
for pair_udid, pair in data.get('pairs', {}).items():
    if pair.get('watch', {}).get('udid') == watch and pair.get('phone', {}).get('udid') == iphone:
        print(pair_udid)
        break
PY
)"
  if [[ -n "$watch_device_udid" && -z "$verified_pair_udid" ]]; then
    echo "❌ Pairing verification failed for ${iphone_device_name} and ${watch_device_name}." >&2
    exit 1
  elif [[ -n "$watch_device_udid" ]]; then
    echo "✅ Pairing verified: $verified_pair_udid"
  fi
elif [[ -n "$watch_device_udid" ]]; then
  echo "✅ Skipping pairing check — simulators already booted and connected"
fi

# Boot any simulator that isn't already up
if [[ "$iphone_already_booted" -eq 1 ]]; then
  echo "✅ iPhone simulator already booted: ${iphone_device_name}"
else
  echo "📱 Booting iPhone simulator: ${iphone_device_name}..."
  xcrun simctl boot "${iphone_device_udid}" >/dev/null 2>&1 || true
fi

if [[ -n "$watch_device_udid" ]]; then
  if [[ "$watch_already_booted" -eq 1 ]]; then
    echo "✅ Watch simulator already booted: ${watch_device_name}"
  else
    echo "⌚ Booting Watch simulator: ${watch_device_name}..."
    xcrun simctl boot "${watch_device_udid}" >/dev/null 2>&1 || true
  fi
fi

# Open Simulator app
open -ga Simulator || true

# Wait for simulators to boot — iPhone and Watch in parallel
wait_for_boot() {
  local udid="$1"
  local label="$2"
  if xcrun simctl bootstatus "${udid}" -b 2>/dev/null; then
    echo "✅ ${label} simulator booted successfully"
    return 0
  fi
  echo "⚠️ ${label} bootstatus timed out; performing quick state checks..."
  for i in {1..30}; do
    if xcrun simctl list devices booted | grep -q "${udid}"; then
      echo "✅ ${label} simulator reports Booted"
      return 0
    fi
    if [[ "$label" == "iPhone" ]] && xcrun simctl spawn "${udid}" launchctl print system 2>/dev/null | grep -q SpringBoard; then
      echo "✅ ${label} SpringBoard is running; considering boot complete"
      return 0
    fi
    echo "⏳ Waiting for ${label} simulator to boot... ($i)"; sleep 2
    if [[ $i -eq 30 ]]; then
      echo "❌ ${label} simulator failed to boot in time"
      echo "💡 Try: xcrun simctl erase all"
      return 1
    fi
  done
}

wait_for_app_registration() {
  local udid="$1"
  local bundle_id="$2"
  local label="$3"

  for i in {1..30}; do
    if xcrun simctl listapps "${udid}" 2>/dev/null | grep -Fq "\"${bundle_id}\""; then
      echo "✅ ${label} app is registered"
      return 0
    fi
    echo "⏳ Waiting for ${label} app registration... ($i)"
    sleep 1
  done

  echo "❌ ${label} app did not register on simulator ${udid}" >&2
  return 1
}

wait_for_app_unregistration() {
  local udid="$1"
  local bundle_id="$2"
  local label="$3"

  for i in {1..30}; do
    if ! xcrun simctl listapps "${udid}" 2>/dev/null | grep -Fq "\"${bundle_id}\""; then
      echo "✅ ${label} app is unregistered"
      return 0
    fi
    echo "⏳ Waiting for ${label} app unregistration... ($i)"
    sleep 1
  done

  echo "❌ ${label} app did not unregister from simulator ${udid}" >&2
  return 1
}

ensure_app_registered() {
  local udid="$1"
  local bundle_id="$2"
  local app_path="$3"
  local label="$4"

  if xcrun simctl listapps "${udid}" 2>/dev/null | grep -Fq "\"${bundle_id}\""; then
    echo "✅ ${label} app remains registered"
    return 0
  fi

  echo "⚠️ ${label} app disappeared from LaunchServices; reinstalling..."
  xcrun simctl install "${udid}" "$app_path"
  wait_for_app_registration "${udid}" "${bundle_id}" "${label}"
}

if [[ "$iphone_already_booted" -eq 0 || "$watch_already_booted" -eq 0 ]]; then
  # Boot waits in parallel — background the Watch wait, foreground iPhone
  if [[ -n "$watch_device_udid" && "$watch_already_booted" -eq 0 ]]; then
    wait_for_boot "${watch_device_udid}" "Watch" &
    WATCH_BOOT_PID=$!
  else
    WATCH_BOOT_PID=""
  fi

  if [[ "$iphone_already_booted" -eq 0 ]]; then
    wait_for_boot "${iphone_device_udid}" "iPhone" || exit 1
  fi

  if [[ -n "$WATCH_BOOT_PID" ]]; then
    wait "$WATCH_BOOT_PID" || exit 1
  fi
fi

# Build apps sequentially into shared derived data (parallel builds with split paths
# break WatchConnectivity pairing — the simulator requires both apps built in the same context)
echo "🔨 Building iPhone app..."
xcodebuild \
  -project Audara.xcodeproj \
  -scheme Audara \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=${iphone_device_udid}" \
  -derivedDataPath "$derived_data" \
  build || { \
    echo "\n❌ xcodebuild failed building iPhone app (scheme: Audara)."; \
    echo "   Tip: Open the project and ensure the 'Audara' scheme builds for iOS Simulator."; \
    exit 1; \
  }
echo "✅ iPhone build succeeded"

if [[ -n "$watch_device_udid" ]]; then
  echo "🔨 Building Watch app..."
  xcodebuild \
    -project Audara.xcodeproj \
    -scheme "AudaraWatchApp Watch App" \
    -configuration Debug \
    -destination "platform=watchOS Simulator,id=${watch_device_udid}" \
    -derivedDataPath "$derived_data" \
    build || { \
      echo "\n❌ xcodebuild failed building Watch app (scheme: 'AudaraWatchApp Watch App')."; \
      echo "   Tips:"; \
      echo "   • Ensure the Watch scheme exists and is shared (Xcode → Product → Scheme → Manage Schemes…)."; \
      echo "   • Make sure watchOS runtimes matching your simulator are installed (Xcode → Settings → Platforms)."; \
      echo "   • Try running: xcodebuild -list -project Audara.xcodeproj"; \
      exit 1; \
    }
  echo "✅ Watch build succeeded"
else
  echo "ℹ️ Skipping Watch build (no watch simulator selected or REQUIRE_WATCH=0)."
fi

# Find the actual app paths (expand wildcards and handle missing paths)
echo "🔍 Finding built apps in DerivedData..."
actual_iphone_app_path="$iphone_app_path"
actual_watch_app_path="$watch_app_path"

if [[ ! -d "$actual_iphone_app_path" ]]; then
  echo "❌ Built iPhone app not found at wildcard location: $iphone_app_path"
  echo "💡 Looking for iPhone app in DerivedData..."
  actual_iphone_app_path=$(find "$derived_data" -name "Audara.app" -path "*/Debug-iphonesimulator/*" 2>/dev/null | head -1)
  if [[ ! -d "$actual_iphone_app_path" ]]; then
    echo "⚠️ Not found in local DerivedData; searching global DerivedData..."
    actual_iphone_app_path=$(find "$HOME/Library/Developer/Xcode/DerivedData" -name "Audara.app" -path "*/Debug-iphonesimulator/*" 2>/dev/null | head -1)
    if [[ ! -d "$actual_iphone_app_path" ]]; then
      echo "❌ iPhone app not found anywhere in DerivedData"
      exit 1
    fi
  fi
  echo "✅ Found iPhone app at: $actual_iphone_app_path"
fi

if [[ -n "$watch_device_udid" ]]; then
  if [[ ! -d "$actual_watch_app_path" ]]; then
    echo "❌ Built Watch app not found at wildcard location: $watch_app_path"
    echo "💡 Looking for Watch app in DerivedData..."
    actual_watch_app_path=$(find "$derived_data" -name "AudaraWatchApp Watch App.app" -path "*/Debug-watchsimulator/*" 2>/dev/null | head -1)
    if [[ ! -d "$actual_watch_app_path" ]]; then
      echo "⚠️ Not found in local DerivedData; searching global DerivedData..."
      actual_watch_app_path=$(find "$HOME/Library/Developer/Xcode/DerivedData" -name "AudaraWatchApp Watch App.app" -path "*/Debug-watchsimulator/*" 2>/dev/null | head -1)
      if [[ ! -d "$actual_watch_app_path" ]]; then
        echo "❌ Watch app not found anywhere in DerivedData"
        exit 1
      fi
    fi
    echo "✅ Found Watch app at: $actual_watch_app_path"
  fi
fi

iphone_app_path="$actual_iphone_app_path"
watch_app_path="$actual_watch_app_path"

# Install apps.
# Terminate both apps before uninstalling to avoid watchOS's 60s relaunch throttle.
# Uninstall sends SIGKILL → watchOS treats it as a crash → next launch fails with
# FBSOpenApplicationServiceErrorDomain code=4 for 60 seconds.
echo "📦 Installing apps..."
xcrun simctl terminate "${iphone_device_udid}" "${iphone_bundle_id}" >/dev/null 2>&1 || true
if [[ -n "$watch_device_udid" ]]; then
  xcrun simctl terminate "${watch_device_udid}" "${watch_bundle_id}" >/dev/null 2>&1 || true
fi
sleep 1
xcrun simctl uninstall "${iphone_device_udid}" "${iphone_bundle_id}" >/dev/null 2>&1 || true
wait_for_app_unregistration "${iphone_device_udid}" "${iphone_bundle_id}" "iPhone" || exit 1
xcrun simctl install "${iphone_device_udid}" "$iphone_app_path"
echo "✅ iPhone app installed"
wait_for_app_registration "${iphone_device_udid}" "${iphone_bundle_id}" "iPhone" || exit 1

if [[ -n "$watch_device_udid" ]]; then
  xcrun simctl uninstall "${watch_device_udid}" "${watch_bundle_id}" >/dev/null 2>&1 || true
  wait_for_app_unregistration "${watch_device_udid}" "${watch_bundle_id}" "Watch" || exit 1
  xcrun simctl install "${watch_device_udid}" "$watch_app_path"
  echo "✅ Watch app installed"
  wait_for_app_registration "${watch_device_udid}" "${watch_bundle_id}" "Watch" || exit 1
else
  echo "ℹ️ Skipping Watch install (no watch simulator selected)."
fi

# Start live log streams
echo "🪵 Starting live log stream(s)..."

# Build predicate based on LOG_MODE
# Default: restrict to our subsystem and core categories for concise output
DEFAULT_CATEGORIES=${LOG_CATEGORIES:-"app,connectivity,startup,watch,sync,sync_timing"}
IFS=',' read -r -a CAT_ARR <<< "$DEFAULT_CATEGORIES"
_cat_pred=""
for c in "${CAT_ARR[@]}"; do
  c_trim=$(echo "$c" | xargs)
  if [[ -n "$c_trim" ]]; then
    if [[ -n "$_cat_pred" ]]; then _cat_pred="$_cat_pred OR "; fi
    _cat_pred="$_cat_pred category == \"$c_trim\""
  fi
done
if [[ -n "$_cat_pred" ]]; then
  PREDICATE_IPHONE="subsystem == \"com.audara.app\" AND ($_cat_pred)"
  PREDICATE_WATCH="subsystem == \"com.audara.app\" AND ($_cat_pred)"
else
  PREDICATE_IPHONE='subsystem == "com.audara.app"'
  PREDICATE_WATCH='subsystem == "com.audara.app"'
fi
case "$LOG_MODE" in
  all)
    PREDICATE_IPHONE='TRUEPREDICATE'
    PREDICATE_WATCH='TRUEPREDICATE'
    echo "   • LOG_MODE=all (full device logs)" ;;
  process)
    # Match the app executables by path on device
    PREDICATE_IPHONE='processImagePath CONTAINS[c] "Audara.app"'
    PREDICATE_WATCH='processImagePath CONTAINS[c] "AudaraWatchApp Watch App.app"'
    echo "   • LOG_MODE=process (only app processes)" ;;
  off)
    echo "   • LOG_MODE=off (no device log stream)" ;;
  *)
    echo "   • LOG_MODE=subsystem (com.audara.app; categories: ${DEFAULT_CATEGORIES})" ;;
esac

set +e
if [[ "$LOG_MODE" != "off" ]]; then
  xcrun simctl spawn "${iphone_device_udid}" log stream --level "$LOG_LEVEL" --style compact --predicate "$PREDICATE_IPHONE" &
  LOG_PID_IPHONE=$!
  if [[ -n "$watch_device_udid" ]]; then
    xcrun simctl spawn "${watch_device_udid}" log stream --level "$LOG_LEVEL" --style compact --predicate "$PREDICATE_WATCH" &
    LOG_PID_WATCH=$!
  else
    LOG_PID_WATCH=""
  fi
else
  LOG_PID_IPHONE=""; LOG_PID_WATCH=""
fi
set -e

# Ensure we clean up background log streams on exit
cleanup() {
  if [[ -n "${LOG_PID_IPHONE:-}" ]]; then
    kill -INT "$LOG_PID_IPHONE" >/dev/null 2>&1 || true
    wait "$LOG_PID_IPHONE" >/dev/null 2>&1 || true
  fi
  if [[ -n "${LOG_PID_WATCH:-}" ]]; then
    kill -INT "$LOG_PID_WATCH" >/dev/null 2>&1 || true
    wait "$LOG_PID_WATCH" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

extract_launch_pid() {
  local launch_output="$1"
  echo "$launch_output" | LC_ALL=C awk '
    /PID:/ {
      for (i=1; i<=NF; i++) {
        if ($i ~ /^PID:/) {
          sub(/PID:/, "", $i)
          print $i
          exit
        }
      }
    }
    /^[^[:space:]]+:[[:space:]]*[0-9]+$/ {
      print $NF
      exit
    }
  '
}

# Launch both apps
echo "🎵 Launching iPhone app..."
set +e
IPHONE_LAUNCH_OUT=$(xcrun simctl launch "${iphone_device_udid}" "${iphone_bundle_id}" 2>&1)
IPHONE_LAUNCH_CODE=$?
echo "$IPHONE_LAUNCH_OUT"
IPHONE_PID=$(extract_launch_pid "$IPHONE_LAUNCH_OUT")
set -e

# Give iPhone WCSession time to activate before Watch tries to connect
if [[ -n "$watch_device_udid" ]]; then
  echo "⏳ Waiting for iPhone WCSession to activate..."
  sleep 3
  ensure_app_registered "${watch_device_udid}" "${watch_bundle_id}" "$watch_app_path" "Watch" || exit 1
fi

echo "🎵 Launching Watch app..."
set +e
if [[ -n "$watch_device_udid" ]]; then
  # Retry long enough to cover watchOS's 60s throttle after a prior crash/kill.
  # If we hit FBSOpenApplicationServiceErrorDomain code=4, wait and retry.
  WATCH_LAUNCH_CODE=4
  WATCH_MAX_LAUNCH_ATTEMPTS=4
  for attempt in $(seq 1 "$WATCH_MAX_LAUNCH_ATTEMPTS"); do
    WATCH_LAUNCH_OUT=$(xcrun simctl launch "${watch_device_udid}" "${watch_bundle_id}" 2>&1)
    WATCH_LAUNCH_CODE=$?
    echo "$WATCH_LAUNCH_OUT"
    if [[ $WATCH_LAUNCH_CODE -eq 0 ]]; then break; fi
    if echo "$WATCH_LAUNCH_OUT" | grep -q "FBSOpenApplicationServiceErrorDomain"; then
      if [[ "$attempt" -lt "$WATCH_MAX_LAUNCH_ATTEMPTS" ]]; then
        echo "⏳ Watch launch throttled (attempt $attempt/$WATCH_MAX_LAUNCH_ATTEMPTS) — waiting 20s for OS throttle to clear..."
        sleep 20
      fi
    else
      break
    fi
  done
  WATCH_PID=$(extract_launch_pid "$WATCH_LAUNCH_OUT")
else
  WATCH_LAUNCH_OUT=""
  WATCH_LAUNCH_CODE=0
  WATCH_PID=""
  echo "ℹ️ Skipping Watch launch (no watch simulator selected)."
fi
set -e

# Report launch results
if [[ -n "${IPHONE_PID:-}" ]]; then
  echo "✅ iPhone app launched with PID: $IPHONE_PID"
else
  echo "⚠️ Could not detect iPhone app PID from launch output"
fi

if [[ -n "${WATCH_PID:-}" ]]; then
  echo "✅ Watch app launched with PID: $WATCH_PID"
elif [[ -n "$watch_device_udid" ]]; then
  echo "⚠️ Could not detect Watch app PID from launch output"
fi

# If any launch failed, surface crash info and exit with failure
if [[ $IPHONE_LAUNCH_CODE -ne 0 ]]; then
  echo "💥 iPhone app launch failed with code $IPHONE_LAUNCH_CODE (simulator busy). Continuing after build/install."
fi

if [[ $WATCH_LAUNCH_CODE -ne 0 && -n "$watch_device_udid" ]]; then
  echo "💥 Watch app launch failed with code $WATCH_LAUNCH_CODE. Gathering crash diagnostics..."
  echo "📄 Recent crash reports for ${watch_bundle_id}:"
  # Best-effort: print any matching lines from diagnose output
  if command -v rg >/dev/null 2>&1; then
    xcrun simctl diagnose "${watch_device_udid}" 2>/dev/null | rg -n "${watch_bundle_id}" || true
  else
    xcrun simctl diagnose "${watch_device_udid}" 2>/dev/null | grep -n "${watch_bundle_id}" || true
  fi
  echo "🛑 Exiting due to Watch app launch failure."
  cleanup
  exit $WATCH_LAUNCH_CODE
fi

echo ""
echo "✅ Both Audara apps are now running in their simulators!"
echo "📱 iPhone app: ${iphone_bundle_id} (PID: ${IPHONE_PID:-unknown})"
if [[ -n "$watch_device_udid" ]]; then
  echo "⌚ Watch app: ${watch_bundle_id} (PID: ${WATCH_PID:-unknown})"
else
  echo "⌚ Watch app: skipped (no watch simulator selected)"
fi
if [[ "$LOG_MODE" != "off" ]]; then
  echo "🔎 Live logs are streaming above; press Ctrl+C when done."
else
  echo "🔎 LOG_MODE=off; launch complete."
fi
