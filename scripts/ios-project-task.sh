#!/usr/bin/env bash
set -euo pipefail

if [[ "${HEALTHMULE_XCODE_LOCKED:-}" != "1" ]]; then
  echo "error: Run iOS project tasks through scripts/with-xcode-lock.sh." >&2
  exit 1
fi

task="${1:-}"
case "${task}" in
  project | build | test | smoke | harness | run | clean) ;;
  *)
    echo "usage: $0 {project|build|test|smoke|harness|run|clean}" >&2
    exit 64
    ;;
esac

package_resolution_flags=(
  -disableAutomaticPackageResolution
  -skipPackageUpdates
)

case "${task}" in
  test | smoke | harness | run)
    selected="$(/usr/bin/xcode-select -p 2>/dev/null || echo unknown)"
    if [[ ! -x "${selected}/usr/bin/simctl" ]]; then
      suggested=""
      for xcode_app in /Applications/Xcode.app /Applications/Xcode-*.app; do
        if [[ -x "${xcode_app}/Contents/Developer/usr/bin/xcodebuild" ]]; then
          suggested="${xcode_app}"
          break
        fi
      done
      echo "error: make ${task} needs xcode-select to point at a full Xcode." >&2
      echo "       Currently selected: ${selected}" >&2
      if [[ -n "${suggested}" ]]; then
        echo "       Fix it with: sudo xcode-select -s ${suggested}" >&2
      else
        echo "       No full Xcode found under /Applications; install one first." >&2
      fi
      echo "       'make verify' and 'make build' work without this." >&2
      exit 78
    fi
    ;;
esac

./scripts/generate-project.sh

case "${task}" in
  project)
    exit 0
    ;;
  build)
    exec ./scripts/xcodebuild.sh build \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      -destination "generic/platform=iOS Simulator" \
      -derivedDataPath .artifacts/DerivedData \
      "${package_resolution_flags[@]}" \
      CODE_SIGNING_ALLOWED=NO
    ;;
  test)
    destination="$(./scripts/simulator-destination.sh)"
    simulator_id="${destination##*=}"
    if [[ -n "${HEALTHMULE_TEST_WORKERS:-}" ]]; then
      workers="${HEALTHMULE_TEST_WORKERS}"
    else
      mem_bytes="$(/usr/sbin/sysctl -n hw.memsize 2>/dev/null || echo 0)"
      if (( mem_bytes >= 12884901888 )); then
        workers=2
      else
        workers=1
      fi
    fi

    boot_pid=""
    simulator_owned=0
    if (( workers <= 1 )); then
      if ! ./scripts/xcrun.sh simctl list devices available |
        ./scripts/parse-booted-iphone-ids.sh |
        grep -Fqx -- "${simulator_id}"; then
        simulator_owned=1
        (
          ./scripts/xcrun.sh simctl boot "${simulator_id}" >/dev/null 2>&1 || true
          ./scripts/xcrun.sh simctl bootstatus "${simulator_id}" -b >/dev/null
        ) &
        boot_pid=$!
      fi
      cleanup_test_sim() {
        local status=$?
        trap - EXIT
        if [[ -n "${boot_pid}" ]]; then
          wait "${boot_pid}" 2>/dev/null || true
        fi
        if (( simulator_owned == 1 )); then
          ./scripts/xcrun.sh simctl shutdown "${simulator_id}" >/dev/null 2>&1 || true
        fi
        exit "${status}"
      }
      trap cleanup_test_sim EXIT
    fi

    ./scripts/xcodebuild.sh build-for-testing \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      -destination "${destination}" \
      -derivedDataPath .artifacts/DerivedData \
      "${package_resolution_flags[@]}" \
      CODE_SIGNING_ALLOWED=YES \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY=-

    if [[ -n "${boot_pid}" ]]; then
      wait "${boot_pid}"
      boot_pid=""
    fi

    parallel_flags=()
    if (( workers > 1 )); then
      parallel_flags=(
        -parallel-testing-enabled YES
        -parallel-testing-worker-count "${workers}"
      )
    fi

    ./scripts/xcodebuild.sh test-without-building \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      -skip-testing:HealthMuleUITests/HealthMuleUITests/testAgentHarnessCapturesCriticalStates \
      -destination "${destination}" \
      -derivedDataPath .artifacts/DerivedData \
      ${parallel_flags[@]+"${parallel_flags[@]}"} \
      -collect-test-diagnostics never \
      -enableCodeCoverage NO \
      "${package_resolution_flags[@]}" \
      CODE_SIGNING_ALLOWED=YES \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY=-
    ;;
  smoke)
    destination="$(./scripts/simulator-destination.sh)"
    simulator_id="${destination##*=}"

    exec ./scripts/with-simulator-lifecycle.sh \
      "${simulator_id}" \
      ./scripts/xcodebuild.sh test \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      "-only-testing:HealthMuleUITests/HealthMuleUITests/testAppShellUsesFocusedNavigation" \
      -destination "${destination}" \
      -derivedDataPath .artifacts/DerivedData \
      "${package_resolution_flags[@]}" \
      CODE_SIGNING_ALLOWED=YES \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY=-
    ;;
  harness)
    destination="$(./scripts/simulator-destination.sh)"
    simulator_id="${destination##*=}"
    output_root="${HEALTHMULE_HARNESS_OUTPUT:-.artifacts/agent-harness}"
    run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
    run_directory="${output_root}/run-${run_id}"
    result_bundle="${run_directory}/HealthMuleHarness.xcresult"
    attachments_directory="${run_directory}/attachments"

    mkdir -p "${run_directory}"

    set +e
    ./scripts/with-simulator-lifecycle.sh \
      "${simulator_id}" \
      ./scripts/xcodebuild.sh test \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      "-only-testing:HealthMuleUITests/HealthMuleUITests/testAgentHarnessCapturesCriticalStates" \
      -destination "${destination}" \
      -derivedDataPath .artifacts/DerivedData \
      -resultBundlePath "${result_bundle}" \
      "${package_resolution_flags[@]}" \
      CODE_SIGNING_ALLOWED=YES \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY=-
    test_status=$?
    set -e

    postprocess_status=0
    if [[ ! -d "${result_bundle}" ]]; then
      postprocess_status=1
    elif ! mkdir -p "${attachments_directory}"; then
      postprocess_status=1
    else
      if ! ./scripts/xcrun.sh xcresulttool get test-results summary \
        --path "${result_bundle}" \
        --compact >"${run_directory}/summary.json"; then
        postprocess_status=1
      fi
      if ! ./scripts/xcrun.sh xcresulttool export attachments \
        --path "${result_bundle}" \
        --output-path "${attachments_directory}"; then
        postprocess_status=1
      fi
    fi

    printf 'HealthMule harness artifacts: %s\n' "$(cd "${run_directory}" && pwd)"
    if (( test_status != 0 )); then
      exit "${test_status}"
    fi
    exit "${postprocess_status}"
    ;;
  run)
    exec ./scripts/run-simulator.sh
    ;;
  clean)
    exec ./scripts/xcodebuild.sh clean \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      -derivedDataPath .artifacts/DerivedData
    ;;
esac
