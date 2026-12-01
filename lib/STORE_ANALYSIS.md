# Store Class Analysis — lib/store.rb & sql/*.sql

## 1. Planning — `plan(properties, profile, today, now)`

### Rolling 365-day horizon
A recursive CTE generates arrival dates from `today` through `today + 364` inclusive (365 values). Ruby first parses `today` with `Date.iso8601` and encodes both bounds with `Store#literal` as `CAST(X'…' AS TEXT)`, so a malformed or injected date cannot reach SQLite.

### Property lifecycle
1. `UPDATE property SET active=0` deactivates all existing properties.
2. `INSERT OR IGNORE … ON CONFLICT DO UPDATE SET active=1 WHERE listing=excluded.listing` reactivates input keys while preserving their historical identity (listing text cannot change).
3. Properties outside the input list become inactive; their stays are kept (not dropped) and accumulate past observations.

`plan` also rejects a non-Hash or empty preset, a non-string profile, non-string keys or listings, duplicate listing IDs, a remapped existing key, and a listing already owned by another key. The last check runs before the transaction so the `property.listing` UNIQUE constraint cannot abort a batch with an opaque SQLite error.

### Gap repair via `incomplete` CTE
For each **(active property, arrival)** pair where fewer than 56 (= 8×7) stays exist, cross-joins the 8 guest counts against 7 lengths and inserts missing rows with `ON CONFLICT DO NOTHING`. New stays receive `due=now`.

Existing planned stays whose arrival falls within the window and who have **no observation** retain their pre-set due time — the `refresh_schedule` UPDATE does not fire because the view produces NULL without an observation row. This preserves manual scheduling during gap repair.

### Refresh cadence sync
After insertion, previously scheduled stays are brought onto current cadence:

```sql
UPDATE stay AS s SET due=r.due
FROM refresh_schedule AS r
WHERE s.id=r.stay_id AND s.failures=0 AND s.due>#{now} AND r.due<s.due
  AND s.arrival BETWEEN #{literal(today)} AND #{literal(today+364)}
  AND s.property_id IN (SELECT id FROM property WHERE active=1);
```

Only applies when failures=0 (successful past), the computed schedule is sooner than the current deadline, and the property is currently active. Preserves pending retry deadlines (failures>0).

### Reactivation caveat
When a property is deactivated, its stays and observations remain. Reactivation regenerates only arrival dates inside the current UTC window that are missing; dates that have already passed are not recreated. Stays for still-future dates continue to accumulate observations.

---

## 2. Batch Selection — `batch(today, now, limit, prefer_refresh:)`

### Eligibility
`active=1 AND due<=now AND arrival BETWEEN today AND today+364`. `today` is parsed with `Date.iso8601`, both bounds are encoded with `Store#literal`, and `now` and `limit` are coerced to integers. A stay must belong to an active property and be due at or before the current instant.

### Rotation turn system
The worker tracks a four-request cycle via the `rotation.turn` singleton (mod 4). When `turn==3`, `prefer_refresh=true` signals that this request should target a **refreshed** stay (one that already has at least one observation).

### Two-phase selection
With `prefer_refresh`:
1. Inner query finds the single highest-priority stay with an existing observation (`EXISTS observation`), using the existing `stay_due` index.
2. Falls back to an ordinary eligible stay if no observed stay exists.
3. Outer CTE then fetches all stays sharing the same (arrival, guests, nights) triple from the selected primary, ordered by `(stay.id=first.id) DESC, due, id`, limited to `limit`.

Without `prefer_refresh`, the `seen` clause is empty — ordinary priority ordering applies.

The reserved turn can be "wasted" if no observed stay is available; the fallback ensures progress.

---

## 3. Refresh Cadence

### Base factors
- **Guest count**: `[48, 30, 42, 24, 72, 36, 96, 60]` hours — indexed by guests 1–8.
- **Length factor**: `[1.15, 1.0, 1.5, 2, 3, 4, 5]` — indexed by nights 1–7.
- **`interval_hours`** = `GUEST_HOURS[guests] × LENGTH_FACTOR[nights]` (declared REAL in new databases; older INTEGER-affinity tables still hold REAL values for 1.15 products).

### Arrival window multipliers
| Window             | Multiplier | SQL expression                          |
|--------------------|-----------|-----------------------------------------|
| ≤ 7 days           | 1×        | `max(arrival_utc − 7d, observed + 1·b)` |
| 8–30 days          | 3×        | `max(arrival_utc − 30d, observed + 3·b)`|
| 31–90 days         | 7×        | `max(arrival_utc − 90d, observed + 7·b)`|
| > 90 days          | 14×       | `observed + 14·b`                       |

The `refresh_schedule` view computes the next due time as:

```sql
min(
  observed + 14*base_seconds,                                      -- absolute ceiling
  max(arrival_utc − 90d,   observed + 7*base_seconds),            -- 31–90d cap
  max(arrival_utc − 30d,   observed + 3*base_seconds),            -- 8–30d cap
  max(arrival_utc −  7d,   observed + 1*base_seconds)             -- ≤7d cap
)
```

The nested `max(..., ...)` selects the latest valid bound between the arrival-based hard cap and the growth-cap (`N · base_seconds`). The outer `min` picks the earliest feasible refresh across all tiers. For long-lead stays (>90d), the first term dominates; as the arrival approaches, tighter caps take over automatically. The multipliers are growth caps, not the effective interval at every lead time: at eight days out a one-day-old quote can already satisfy the 1× term once the seven-day window opens.

`refresh_schedule` converts `interval_hours` to whole seconds with `CAST(round(interval_hours * 3600) AS INTEGER)` before applying integer multipliers. This avoids losing one second to binary floating-point truncation for one-night stays (48 × 1.15 h = 198,720 s). The schema drops and recreates the view on every writable open, so populated databases also receive the corrected definition.

Verified boundary transitions from noon UTC: lead=7→1×, lead=8→1×, lead=31→3×, lead=91→7× and lead=180→14×, plus fractional one-night intervals of 198,720 s and 124,200 s.

---

## 4. Failure Handling — `retry_batch(batch, now, shared:, retry_after:)`

### Stay-level backoff
```
prior = max(failures in batch)
stay_delay = clamp(60 × 2^prior, 0..10, retry_after)
```

Exponential: `60, 120, 240, 480, …` up to 60×2^10 = 61,440s. Clamped to 60s minimum (even with prior=0).

### Provider-wide backoff (shared)
When `shared=true` (HTTP 4xx server errors, timeouts, connection resets):
```
failures = current provider_backoff.failure_count
shared_delay = clamp(clamp(60 × 2^failures, 0..6), 3600, retry_after)
```

Capped lower: max(60×2^failures, 3600). The Retry-After header takes precedence over both caps.

### Database effect
- Increments every stay's `failures` counter by 1.
- Sets `due = now + stay_delay` (the maximum of stay-delay, shared-delay, and Retry-After).
- Inserts/upserts into `provider_backoff` with failure count incremented by 1.
- Updates `quota.resume_at` to at least `now + shared_delay`.

Uses `BEGIN IMMEDIATE` (fixed) to guarantee exclusive write access, avoiding serialization delays under WAL concurrency. `retry_batch` also rejects an empty batch, coerces IDs, failure counters, `now` and `retry_after` to integers, and clamps negative retry values and failure counts to zero before computing the exponent.

---

## 5. Observation Recording — `record(batch, prices, now)`

For each job in the batch:
1. Extracts the amount from `prices[job['listing']]`; `prices` must be a Hash.
2. `cents_literal` returns `NULL` for nil, or an exact nonnegative integer no larger than SQLite's signed 64-bit maximum. Fractional, negative, complex and non-numeric values raise before any SQL is issued.
3. Computes `observed = max(now, last_observed + 1)` for that stay inside the INSERT, so a same-second refresh appends a distinct row rather than colliding with the WITHOUT ROWID primary key.
4. Inserts `observation(stay_id, observed, total_cents)` and, in the same transaction, updates the stay to `due = refresh_schedule.due` and `failures = 0`. The view reads the inserted timestamp.

At the end of the batch transaction: `DELETE FROM provider_backoff` wipes the provider-wide backoff state, allowing fresh starts on the next success.

Uses `BEGIN IMMEDIATE` (fixed) for write serialization protection.

---

## Fixes Applied

### Fix 1: Missing index on `observation(stay_id)`
**File**: `sql/schema.sql` — added `CREATE INDEX observation_stay ON observation(stay_id);`

**Impact**: All queries touching `refresh_schedule` join `observation o ON o.stay_id=s.id`. Without an index, this forces a full scan of every observation for every stay lookup. Adding the index speeds up the refresh-due computation in `record()` and `plan()`.

### Fix 2 (revised): `interval_hours` column type restored to REAL
**File**: `sql/schema.sql` — declared `interval_hours REAL NOT NULL`.

**Rationale**: The 1.15 one-night factor produces fractional hours (48 × 1.15 = 55.2), so an INTEGER declaration did not prevent SQLite from storing REAL values under type affinity and was misleading. `refresh_schedule` now rounds to whole seconds before integer arithmetic. Existing databases with an INTEGER-affinity column keep their REAL values and schedule identically; no data migration is required.

### Fix 3: SQL injection vulnerability in `next_due`
**File**: `lib/store.rb` — changed direct string interpolation of `today` to use `literal(today)` and `literal(today + 364)`

**Before**: `BETWEEN '#{today}' AND '#{today+364}'`  
**After**: `BETWEEN #{literal(today)} AND #{literal(today + 364)}`

**Impact**: `today` originates from `Time.now.utc.to_date`, but every public Store method that accepts a date now parses it with `Date.iso8601` and encodes it with `Store#literal`. Numeric arguments are coerced with `Integer`. This removes direct date interpolation from all store methods.

### Fix 4: Write serialization in `retry_batch` and `record`
**File**: `lib/store.rb` — changed `BEGIN;` to `BEGIN IMMEDIATE;` in both methods

**Impact**: With WAL journal mode, concurrent readers coexist with writers transparently. However, a plain `BEGIN` acquires a reserved-write lock that serializes behind other writers. `BEGIN IMMEDIATE` upgrades immediately to exclusive write access, preventing the slow-down scenario where multiple workers queue behind a long-running writer. Critical for `retry_batch` (reads + writes `provider_backoff`) and `record` (clears `provider_backoff` after committing observations).

### Fix 5: Exact price validation and monotonic observation timestamps
**Files**: `lib/store.rb`, `inntrace.rb`

`record` rejects fractional, negative, complex, non-numeric and out-of-range cents before issuing SQL, and stamps a same-second refresh one second after the previous observation. `ingest` now treats a malformed provider result or a failed `record` as an itinerary-specific failure: quota is already reserved, the batch is retried, and the last quote is preserved.

### Fix 6: Deterministic UTC reports and read-only audit
**Files**: `lib/store.rb`, `sql/presets.sql`, `sql/audit.sql`, `inntrace.rb`

`presets` uses the caller's UTC window rather than SQLite's `now`. `audit` reports schema version, profile, quota, rotation, coverage and integrity findings in one read-only JSON document; normal cooldown and retry state is reported rather than flagged.

### Fix 7: Self-healing cadence view
**File**: `sql/schema.sql`

`refresh_schedule` is dropped and recreated on every writable open. A populated database therefore receives whole-second rounding and future cadence fixes without a separate migration.

---

## Edge Cases & Safety Notes

### Null/empty batch handling
`retry_batch` raises `'Cannot retry an empty batch'`; `record` returns immediately for an empty batch. Neither method issues a needless transaction.

### Failed price conversion aborts the batch
`cents_literal` validates every amount before any SQL is issued. A malformed provider result raises inside the `ingest` rescue block, which reserves quota first and then calls `retry_batch`; no partial observations are committed and the last quote is unchanged.

### `literal()` encoding strategy
Converts the UTF-8 byte sequence of the string to hex via `unpack1('H*')` and wraps it as `CAST(X'…' AS TEXT)`. Prevents SQL injection without any risk of quote escaping issues. Verified safe for arbitrary ASCII, Unicode, and control characters. All date arguments are parsed with `Date.iso8601` before encoding, so SQL text stays canonical ISO dates.

### Plan replay preserves retry state
Stays with `failures > 0` are excluded from the refresh-schedule UPDATE (`s.failures=0` filter). Their pre-set `due` time (computed by `retry_batch` as `now + stay_delay`) survives replanning intact.

### Deactivated properties and coverage
Coverage counts only `p.active=1` properties, so deactivated properties don't inflate status metrics. Their stays and observations persist in the database for historical queries (`query`, `history` commands) and would appear again if the property is reactivated.
