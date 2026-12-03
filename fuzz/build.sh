#!/bin/sh
# Build one libFuzzer binary per Ruby parser target.
#
# The host Ruby must expose a shared libruby and its headers.  Set CC to use a
# different compiler.  FUZZ_SANITIZERS defaults to "fuzzer".  AddressSanitizer
# requires Ruby itself to be built with the same sanitizer; a distribution Ruby
# does not initialize under ASan.  FUZZ_SUFFIX names an alternate build.
set -eu

cd "$(dirname "$0")/.."
CC=${CC:-clang}
FUZZ_SANITIZERS=${FUZZ_SANITIZERS:-fuzzer}
FUZZ_SUFFIX=${FUZZ_SUFFIX:-}

RUBY_CFLAGS=$(ruby -rrbconfig -e 'print "-I", RbConfig::CONFIG["rubyhdrdir"], " -I", RbConfig::CONFIG["rubyarchhdrdir"]')
RUBY_LIBS=$(ruby -rrbconfig -e 'print RbConfig::CONFIG["LIBRUBYARG_SHARED"]')

mkdir -p fuzz/bin fuzz/artifacts

for target in config provider envelope competitors ipc; do
    # shellcheck disable=SC2086
    $CC -g -O1 -fno-omit-frame-pointer \
        -fsanitize="$FUZZ_SANITIZERS" \
        $RUBY_CFLAGS \
        -DFUZZ_MODE="\"$target\"" \
        -DFUZZ_TARGETS="\"$PWD/fuzz/targets.rb\"" \
        fuzz/driver.c -o "fuzz/bin/$target-fuzzer$FUZZ_SUFFIX" $RUBY_LIBS
    echo "built fuzz/bin/$target-fuzzer$FUZZ_SUFFIX"
done
