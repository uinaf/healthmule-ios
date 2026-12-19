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
    min_parallel_ram_bytes=12884901888
    if [[ -n "${HEALTHMULE_TEST_WORKERS:-}" ]]; then
      if [[ ! "${HEALTHMULE_TEST_WORKERS}" =~ ^[1-9][0-9]*$ ]]; then
        echo "error: HEALTHMULE_TEST_WORKERS must be a positive integer; got '${HEALTHMULE_TEST_WORKERS}'." >&2
        exit 64
      fi
      workers="${HEALTHMULE_TEST_WORKERS}"
    else
      mem_bytes="$(/usr/sbin/sysctl -n hw.memsize 2>/dev/null || echo 0)"
      if [[ "${mem_bytes}" =~ ^[0-9]+$ ]] && (( mem_bytes >= min_parallel_ram_bytes )); then
        workers=2
      else
        workers=1
      fi
    fi

    result_bundle=".artifacts/FullVerify.xcresult"
    rm -rf "${result_bundle}"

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

    runner=(./scripts/xcodebuild.sh)
    if (( workers > 1 )); then
      parallel_flags=(
        -parallel-testing-enabled YES
        -parallel-testing-worker-count "${workers}"
      )
    else
      runner=(./scripts/with-simulator-lifecycle.sh "${simulator_id}" ./scripts/xcodebuild.sh)
      parallel_flags=(
        -parallel-testing-enabled NO
      )
    fi

    exec "${runner[@]}" test-without-building \
      -quiet \
      -project HealthMule.xcodeproj \
      -scheme HealthMule \
      -skip-testing:HealthMuleUITests/HealthMuleUITests/testAgentHarnessCapturesCriticalStates \
      -destination "${destination}" \
      -derivedDataPath .artifacts/DerivedData \
      -resultBundlePath "${result_bundle}" \
      "${parallel_flags[@]}" \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 120 \
      -maximum-test-execution-time-allowance 300 \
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
      "-only-testing:HealthMuleUITests/HealthMuleNavigationAndSetupUITests/testAppIsOneScreenWithoutTabs" \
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
    mkdir -p "${output_root}"
    run_directory="$(mktemp -d "${output_root}/run-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
    result_bundle="${run_directory}/HealthMuleHarness.xcresult"
    attachments_directory="${run_directory}/attachments"

    test_status=0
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
      CODE_SIGN_IDENTITY=- || test_status=$?
    printf 'HealthMule harness artifacts: %s\n' "$(cd "${run_directory}" && pwd)"
    if [[ ! -d "${result_bundle}" ]]; then
      echo "error: Missing harness result bundle." >&2
      exit "$((test_status == 0 ? 1 : test_status))"
    fi
    mkdir -p "${attachments_directory}"
    summary="${run_directory}/summary.json"
    export_status=0
    ./scripts/xcrun.sh xcresulttool get test-results summary \
      --path "${result_bundle}" --compact >"${summary}" || export_status=1
    ./scripts/xcrun.sh xcresulttool export attachments \
      --path "${result_bundle}" --output-path "${attachments_directory}" || export_status=1
    (( test_status == 0 )) || exit "${test_status}"
    (( export_status == 0 )) || exit "${export_status}"
    jq -e '.passedTests == 1 and .failedTests == 0' "${summary}" >/dev/null ||
      { echo "error: The screenshot test did not pass." >&2; exit 1; }
    jq -e 'any(.[].attachments[]; .exportedFileName | endswith(".png"))' \
      "${attachments_directory}/manifest.json" >/dev/null ||
      { echo "error: No screenshots exported." >&2; exit 1; }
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
