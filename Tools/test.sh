#!/usr/bin/env bash
# Run the tests of the library and of the SMB example on this Mac, or compile the
# library for the other platforms.
#
# The example's tests run against the fake SMB server of TrimlySMBKit, on loopback.
# A skipped test counts as success for `swift test`, so this fails when they were
# skipped, or when none of them ran.
#
#   Tools/test.sh                    all tests
#   Tools/test.sh --asan             under AddressSanitizer
#   Tools/test.sh --tsan             under ThreadSanitizer
#   Tools/test.sh --filter MuxAsset  further arguments go to `swift test`, for both packages
#   Tools/test.sh --platforms        compile only, for iOS, tvOS and visionOS devices
#
# Each sanitizer builds into a directory of its own under .build, so switching
# between them does not rebuild everything.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXAMPLE="${ROOT}/Examples/SMBPlayer"
ARGS=()
BUILD=".build"
SANITIZER=""
PLATFORMS=""

for argument in "$@"; do
    case "${argument}" in
        --asan | --tsan)
            if [[ -n "${SANITIZER}" ]]; then
                echo "test.sh: --asan and --tsan cannot be combined" >&2
                exit 2
            fi
            SANITIZER="${argument}"
            ;;
        --platforms) PLATFORMS="yes" ;;
        *) ARGS+=("${argument}") ;;
    esac
done

if [[ -n "${PLATFORMS}" ]]; then
    if [[ -n "${SANITIZER}" || ${#ARGS[@]} -gt 0 ]]; then
        echo "test.sh: --platforms takes no other arguments" >&2
        exit 2
    fi
    cd "${ROOT}"
    for platform in iOS tvOS visionOS; do
        echo "test.sh: build for ${platform}"
        xcodebuild build -quiet -scheme TrimlyMuxKit -destination "generic/platform=${platform}" \
            -derivedDataPath "${ROOT}/.build/platforms"
    done
    exit 0
fi

case "${SANITIZER}" in
    --asan) ARGS+=(--sanitize=address); BUILD=".build/asan" ;;
    --tsan) ARGS+=(--sanitize=thread); BUILD=".build/tsan" ;;
esac

LOG="$(mktemp "${TMPDIR:-/tmp}/muxkit-test.XXXXXX")"
trap 'rm -f "${LOG}"' EXIT

echo "test.sh: the library"
swift test --package-path "${ROOT}" --scratch-path "${ROOT}/${BUILD}" ${ARGS[@]+"${ARGS[@]}"}

echo "test.sh: the SMB example"
STATUS=0
swift test --package-path "${EXAMPLE}" --scratch-path "${EXAMPLE}/${BUILD}" ${ARGS[@]+"${ARGS[@]}"} 2>&1 \
    | tee "${LOG}" || STATUS=$?
if [[ "${STATUS}" -ne 0 ]]; then
    exit "${STATUS}"
fi

# Swift Testing names each skipped test with the reason given by its trait, and
# the fake server prints a line for each time it starts.
if grep -q 'skipped.*needs the fake SMB server' "${LOG}"; then
    echo "test.sh: tests that need the fake SMB server were skipped" >&2
    exit 1
fi
if ! grep -q 'fake SMB server listening' "${LOG}"; then
    # A filter may leave those tests out; that is the caller's choice.
    case " ${ARGS[*]-} " in
        *" --filter"* | *" --skip"*) ;;
        *)
            echo "test.sh: no test ran against the fake SMB server" >&2
            exit 1
            ;;
    esac
fi
