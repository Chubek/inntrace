#!/bin/sh
# Run every libFuzzer target for FUZZ_SECONDS seconds.
set -eu

cd "$(dirname "$0")/.."
FUZZ_SECONDS=${FUZZ_SECONDS:-60}
FUZZ_MAX_LEN=${FUZZ_MAX_LEN:-16384}

if [ ! -x fuzz/bin/config-fuzzer ]; then
    ./fuzz/build.sh
fi

mkdir -p fuzz/artifacts fuzz/corpus

status=0
for target in config provider envelope competitors ipc; do
    mkdir -p "fuzz/corpus/$target"
    echo "== $target (${FUZZ_SECONDS}s)"
    if ! ./fuzz/bin/"$target"-fuzzer \
        -max_total_time="$FUZZ_SECONDS" \
        -timeout=0 \
        -max_len="$FUZZ_MAX_LEN" \
        -artifact_prefix="fuzz/artifacts/$target-" \
        -print_final_stats=1 \
        "fuzz/corpus/$target" "fuzz/seeds/$target"; then
        status=1
    fi
done
exit "$status"
