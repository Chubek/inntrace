# libFuzzer targets

These targets fuzz the Ruby code that consumes untrusted bytes: survey
configuration, provider JSON, the coordinator/worker IPC envelope, competitor
URL maps, and mailbox messages.  They are development tools, not part of the
deployed service.  The long-form documentation, including triage guidance and
the parser contract, is in [`docs/fuzzing.md`](../docs/fuzzing.md).

## How coverage reaches libFuzzer

InnTRACE is Ruby.  Ruby source is not compiled with sanitizer coverage, so a
plain libFuzzer harness would mutate without feedback.  `driver.c` bridges Ruby
line coverage into libFuzzer's 8-bit counter map:

1. The driver starts `Coverage` before requiring `fuzz/targets.rb`.
2. After each input, `InnTraceFuzz.feed` reads `Coverage.result(clear: true)`.
3. Every executed line in `lib/**` hashes to a counter index.
4. The counter array and a matching PC table are registered with
   `__sanitizer_cov_8bit_counters_init` and `__sanitizer_cov_pcs_init`.

An input that reaches a new Ruby line is therefore a new coverage feature, just
as if the line had been compiled with `-fsanitize-coverage`.

## Target contract

Each target rescues the exception classes the production caller expects
(for example `RuntimeError` for a rejected configuration and
`TraceProvider::InvalidResponse` for malformed upstream JSON).  Any other
exception escapes to the driver, which prints the Ruby backtrace and calls
`abort()`.  libFuzzer records the input as a crash.  This is how the harness
distinguishes "rejected cleanly" from "leaked an implementation exception".

## Build

The host needs a shared `libruby` and the Ruby headers (`ruby.h`).  On Debian
that is `ruby-dev`; the Docker image builds Ruby from the distribution package.

```sh
./fuzz/build.sh
```

Set `CC` to choose a compiler.  `FUZZ_SANITIZERS=fuzzer,address` only works
when Ruby itself was built with AddressSanitizer; a stock distribution Ruby
does not initialize correctly under ASan.  The default build uses libFuzzer
alone plus the Ruby coverage bridge.

## Run

```sh
./fuzz/run.sh            # 60 seconds per target
FUZZ_SECONDS=300 ./fuzz/run.sh
```

Or run one target directly:

```sh
./fuzz/bin/config-fuzzer -max_total_time=120 -timeout=0 \
    -artifact_prefix=fuzz/artifacts/config- \
    fuzz/corpus/config fuzz/seeds/config
```

`-timeout=0` is deliberate.  libFuzzer uses `SIGALRM` for per-input timeouts;
Ruby installs a `SIGALRM` handler that turns the timer into a Ruby
`SignalException`, which looks like a fuzzer crash.  `-max_total_time` and the
outer shell `timeout` bound the campaign instead.

Seeds are curated valid documents.  The corpus directory is scratch space and
is ignored by git.  Reproducers land in `fuzz/artifacts/`; reproduce one with:

```sh
./fuzz/bin/provider-fuzzer fuzz/artifacts/provider-crash-...
```

## Targets

| Binary | Surface |
| --- | --- |
| `config-fuzzer` | `TraceConfig` survey JSON, contracts, profiles, dimensions |
| `provider-fuzzer` | `TraceProvider` Booking.com, Booking.com search, Google Hotels stay/calendar normalization |
| `envelope-fuzzer` | `TraceEngine#result_fields` worker result validation |
| `competitors-fuzzer` | `CompetitorSurvey#load_targets` URL map |
| `ipc-fuzzer` | `TraceMailbox#take` and the coordinator's protocol-failure path |

The provider target consumes a one-byte selector followed by JSON:
`b` Booking.com availability, `s` Booking.com destination search, `g` Google
Hotels stay, `c` Google Hotels price calendar.

## Findings fixed with this harness

- Missing `providers`/`properties` raised `KeyError` instead of a configuration
  error.
- Invalid UTF-8 in configuration identifiers, market codes, competitor keys or
  provider timestamps raised `ArgumentError: invalid byte sequence` instead of
  a clean rejection.
- `JSON.parse` can raise `Encoding::InvalidByteSequenceError`; configuration and
  competitor loaders only rescued `JSON::ParserError`.
- A malformed URI such as `https:o/www.booking.com/hotel/nl/x.html` parses as
  `URI::HTTPS` with a nil path and crashed `CompetitorSurvey#listing_uri`.
- An empty IPC file made `IO#read(length)` return `nil`, so `JSON.parse(nil)`
  raised `TypeError` and the coordinator's `take` did not classify it as a
  protocol failure.
