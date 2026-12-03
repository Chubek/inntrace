# Fuzzing the InnTRACE parsers

InnTRACE accepts untrusted bytes in several places: the survey configuration,
provider responses, the coordinator/worker mailbox, and the competitor URL map.
The harnesses under [`fuzz/`](../fuzz) exercise those parsers with libFuzzer.
They are development and verification tools; the runtime image does not include
the fuzzer binaries or the Ruby headers they need.

Use `test/all.rb` for the normal offline suite. Use these targets when changing
configuration validation, provider normalization, the IPC envelope, or
competitor URL handling.

## Harness architecture

InnTRACE is Ruby, and Ruby source is not compiled with sanitizer coverage, so a
plain libFuzzer harness would mutate without feedback. `fuzz/driver.c` bridges
Ruby line coverage into libFuzzer's 8-bit counter map:

1. The driver calls `Coverage.start(lines: true)` before loading
   `fuzz/targets.rb`.
2. After each input, `InnTraceFuzz.feed` reads
   `Coverage.result(clear: true, stop: false)`.
3. Every executed line in `lib/**` is hashed to a counter index.
4. The counter array and a matching PC table are registered with
   `__sanitizer_cov_8bit_counters_init` and `__sanitizer_cov_pcs_init`.

An input that reaches a new Ruby line becomes a new libFuzzer feature, just as
if that line had been compiled with `-fsanitize-coverage`. Coverage is tracked
only for `lib/`; the harness itself is excluded so it cannot reward its own
bookkeeping.

## The expected-exception contract

Each target rescues the exception classes that the production caller expects:

- configuration and competitor loaders: `JSON::ParserError`,
  `EncodingError`, and `RuntimeError` used for validation failures
- provider normalization: `TraceProvider::InvalidResponse`,
  `TraceProvider::Deferred`, `JSON::ParserError`, and `RuntimeError`
- the mailbox transport: `JSON::ParserError`, `EncodingError`, and the
  `RuntimeError` used for a rejected message

Every other exception escapes to the C driver, which prints the Ruby backtrace
and calls `abort()`. libFuzzer records the input as a crash. This distinction is
the point of the harness: a malformed document may be rejected, but it must not
raise `KeyError`, `NoMethodError`, `ArgumentError` from an encoding operation,
or an implementation-specific `TypeError`.

## Targets

| Binary | Surface |
| --- | --- |
| `config-fuzzer` | `TraceConfig` survey JSON, contracts, profiles, guest/night dimensions |
| `provider-fuzzer` | `TraceProvider` Booking.com availability, Booking.com search, Google Hotels stay and price calendar |
| `envelope-fuzzer` | `TraceEngine#result_fields` worker result validation |
| `competitors-fuzzer` | `CompetitorSurvey#load_targets` property keys, URLs, and stay parameters |
| `ipc-fuzzer` | `TraceMailbox#take` and the coordinator's protocol-failure path |

The provider target consumes one selector byte followed by JSON:

| Byte | Input |
| --- | --- |
| `b` | Booking.com availability response |
| `s` | SerpApi Booking.com destination search response |
| `g` | SerpApi Google Hotels stay response |
| `c` | SerpApi Google Hotels price-calendar response |

The other targets consume JSON or raw file contents directly. Seeds live under
`fuzz/seeds/`; they are curated valid documents, one directory per target.

## Build

The host needs Clang with libFuzzer, a shared `libruby`, and the Ruby headers
(`ruby.h`). On Debian, install `clang ruby-dev`; the build uses `RbConfig` to
find the include paths and `LIBRUBYARG_SHARED`.

```sh
./fuzz/build.sh
```

CMake can build the same harnesses into `build/fuzz/bin`:

```sh
cmake -S . -B build -DCMAKE_C_COMPILER=clang -DINNTRACE_BUILD_FUZZERS=ON
cmake --build build --parallel
```

`./install.sh --fuzzers` does this and reports the build directory. CMake
installs the application and the browser source, but not the fuzzer binaries;
they are development tools that keep pointing at the source `fuzz/targets.rb`.

Set `CC` to choose another compiler. The default is `-fsanitize=fuzzer` plus
the Ruby coverage bridge. `-fsanitize=fuzzer,address` is not useful with a
distribution Ruby: Ruby must itself be built with AddressSanitizer before an
ASan-linked harness can initialize its encodings.

## Run

Run every target for a bounded time:

```sh
./fuzz/run.sh
FUZZ_SECONDS=300 ./fuzz/run.sh
```

Run one target directly:

```sh
./fuzz/bin/provider-fuzzer -max_total_time=120 -timeout=0 \
    -artifact_prefix=fuzz/artifacts/provider- \
    fuzz/corpus/provider fuzz/seeds/provider
```

`-timeout=0` is deliberate. libFuzzer uses `SIGALRM` for per-input timeouts, but
Ruby installs a `SIGALRM` handler that turns the timer into a Ruby
`SignalException`, which the driver reports as a crash. Bound the campaign with
`-max_total_time` and the outer shell `timeout` instead. The repository's
`fuzz/run.sh` does this by default.

New corpus entries are written to `fuzz/corpus/<target>/`; crashes land in
`fuzz/artifacts/`. Both are ignored by git. Reproduce a saved input with:

```sh
./fuzz/bin/provider-fuzzer fuzz/artifacts/provider-crash-...
```

The driver prints the uncaught Ruby exception class, message, and backtrace
before aborting.

## Triage a finding

1. Re-run the artifact alone and read the `UNCAUGHT` and `BACKTRACE` lines.
2. Decide whether the exception is an expected rejection that belongs in the
   target's rescue list, or a real leak from the production code.
3. Fix the production boundary rather than broadening the harness. For an
   untrusted document, the normal fix is either a validation check with the
   module's existing error class or a rescue at the boundary that converts a
   shape error into the documented failure.
4. Add a regression case to `test/trace_check.rb`. The offline suite must pass
   without the fuzzer.
5. Rebuild if the C driver changed; Ruby target changes are picked up at the
   next run.

## Findings fixed with this harness

The initial campaigns found these leaks; each now has a regression test in
`test/trace_check.rb`:

- A survey document missing `providers` or `properties` raised `KeyError`
  instead of the module's configuration error.
- Invalid UTF-8 inside a JSON string produced a Ruby string that
  `String#match?` rejected with `ArgumentError: invalid byte sequence in
  UTF-8` in configuration identifiers, market codes, contract IDs,
  destinations, competitor keys, and provider timestamps.
- `JSON.parse` can raise `Encoding::InvalidByteSequenceError`, which is not
  `JSON::ParserError`. The survey and competitor loaders now convert it to
  their documented configuration error.
- A malformed URL such as `https:o/www.booking.com/hotel/nl/x.html` parses as
  `URI::HTTPS` with a nil host and path. `CompetitorSurvey#listing_uri` now
  rejects it instead of calling `start_with?` on nil.
- An empty IPC file makes `IO#read(length)` return `nil`; passing that to
  `JSON.parse` raised `TypeError`, and the coordinator did not classify it as a
  protocol failure. Empty and undecodable messages are now rejected as
  `Invalid IPC message`, which `TraceEngine#take` records as `protocol`.
- Malformed nested provider fields, such as a non-object
  `recommendation.price` or an out-of-range timestamp that matches the
  timestamp shape, raised `NoMethodError` or `ArgumentError`. Adapter shape
  errors now become `TraceProvider::InvalidResponse`.

## Limitations

- The bridge tracks Ruby line coverage in `lib/**`, not the JSON parser's C
  extension, SQLite, or the Python MCP server. Python-side parsing is covered by
  `test/mcp_check.py` instead.
- The provider target injects a parsed response document; network framing,
  gzip handling, and HTTP status mapping remain covered by the offline suite and
  the authorized live smoke test.
- A fuzzer run is not a substitute for `audit`, `capacity`, or a live provider
  check. It says nothing about whether a quote is semantically correct for a
  real listing.
