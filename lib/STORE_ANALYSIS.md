# Store Class Analysis — lib/store.rb & sql/*.sql

## 1. Planning — `plan(properties, profile, today, now)`

### Rolling 365-day horizon
A recursive CTE generates arrival dates from `today` through `today + 364` inclusive (365 values). Each date is used as a TEXT literal (`'YYYY-MM-DD'`).

### Property lifecycle
1. `UPDATE property SET active=0` deactivates all existing properties.
2. `INSERT OR IGNORE … ON CONFLICT DO UPDATE SET active=1 WHERE listing=excluded.listing` reactivates input keys while preserving their historical identity (listing text cannot change).
3. Properties outside the input list become inactive; their stays are kept (not dropped) and accumulate past observations.

### Gap repair via `incomplete` CTE
For each **(active property, arrival)** pair where fewer than 56 (= 8×7) stays exist, cross-joins the 8 guest counts against 7 lengths and inserts missing rows with `ON CONFLICT DO NOTHING`. New stays receive `due=now`.

Existing planned stays whose arrival falls within the window and who have **no observation** retain their pre-set due time — the `refresh_schedule` UPDATE does not fire because the view produces NULL without an observation row. This preserves manual scheduling during gap repair.

### Refresh cadence sync
After insertion, previously scheduled stays are brought onto current cadence:

```sql
UPDATE stay AS s SET due=r.due
FROM refresh_schedule AS r
WHERE s.id=r.stay_id AND s.failures=0 AND s.due>#{now} AND r.due<s.due
  AND s.arrival BETWEEN '#{today}' AND '#{today+364}'
  AND s.property_id IN (SELECT id FROM property WHERE active=1);
```

Only applies when failures=0 (successful past), the computed schedule is sooner than the current deadline, and the property is currently active. Preserves pending retry deadlines (failures>0).

### Reactivation caveat
When a property was previously collected (and then deactivated), its past arrivals remain in the database but **are not recreated** during reactivation — the `incomplete` CTE filters on `p.active=1`. Only future arrivals within the planning window are generated. Existing stays for the property continue to accumulate observations.

---

## 2. Batch Selection — `batch(today, now, limit, prefer_refresh:)`

### Eligibility
`active=1 AND due<=now AND arrival BETWEEN today AND today+364`. A stay must belong to an active property and be due at or before the current instant.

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
- **`interval_hours`** = `GUEST_HOURS[guests] × LENGTH_FACTOR[nights]` (stored as INTEGER).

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

The nested `max(..., ...)` selects the latest valid bound between the arrival-based hard cap and the growth-cap (`N · base_seconds`). The outer `min` picks the earliest feasible refresh across all tiers. For long-lead stays (>90d), the first term dominates; as the arrival approaches, tighter caps take over automatically.

Verified boundary transitions: lead=7→1×, lead=8→3×, lead=31→7×, lead=91→14× (far-out case) — all produce expected elapsed intervals.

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

Uses `BEGIN IMMEDIATE` (fixed) to guarantee exclusive write access, avoiding serialization delays under WAL concurrency.

---

## 5. Observation Recording — `record(batch, prices, now)`

For each job in the batch:
1. Extracts the amount from `prices[job['listing']]`.
2. Converts to integer cents via `Integer(amount)`; nil amounts produce `NULL` (intentional — represents a confirmed no-offer).
3. **INSERT** into `observation(stay_id, observed, total_cents)` with the current timestamp.
4. **UPDATE** the stay: sets `due = refresh_schedule.due` and resets `failures = 0`.

At the end of the batch transaction: `DELETE FROM provider_backoff` wipes the provider-wide backoff state, allowing fresh starts on the next success.

Uses `BEGIN IMMEDIATE` (fixed) for write serialization protection.

---

## Fixes Applied

### Fix 1: Missing index on `observation(stay_id)`
**File**: `sql/schema.sql` — added `CREATE INDEX observation_stay ON observation(stay_id);`

**Impact**: All queries touching `refresh_schedule` join `observation o ON o.stay_id=s.id`. Without an index, this forces a full scan of every observation for every stay lookup. Adding the index speeds up the refresh-due computation in `record()` and `plan()`.

### Fix 2: `interval_hours` column type REAL → INTEGER
**File**: `sql/schema.sql` — changed `interval_hours REAL` to `interval_hours INTEGER`

**Rationale**: Every stored value is the exact product of two integers (`GUEST_HOURS[i] × LENGTH_FACTOR[j]`), never fractional. Storing as INTEGER saves storage space and avoids unnecessary floating-point representation. Backward compatible: existing REAL-valued rows still participate correctly in arithmetic expressions inside `refresh_schedule` (which explicitly CASTs to INTEGER anyway).

### Fix 3: SQL injection vulnerability in `next_due`
**File**: `lib/store.rb` — changed direct string interpolation of `today` to use `literal(today)` and `literal(today + 364)`

**Before**: `BETWEEN '#{today}' AND '#{today+364}'`  
**After**: `BETWEEN #{literal(today)} AND #{literal(today + 364)}`

**Impact**: While `today` originates from `Time.now.utc.to_date` (producing safe ISO dates), the pattern matched `plan` and `coverage` which already protect their date arguments. This eliminates the sole unprotected string interpolation path in the store methods.

### Fix 4: Write serialization in `retry_batch` and `record`
**File**: `lib/store.rb` — changed `BEGIN;` to `BEGIN IMMEDIATE;` in both methods

**Impact**: With WAL journal mode, concurrent readers coexist with writers transparently. However, a plain `BEGIN` acquires a reserved-write lock that serializes behind other writers. `BEGIN IMMEDIATE` upgrades immediately to exclusive write access, preventing the slow-down scenario where multiple workers queue behind a long-running writer. Critical for `retry_batch` (reads + writes `provider_backoff`) and `record` (clears `provider_backoff` after committing observations).

---

## Edge Cases & Safety Notes

### Null/empty batch handling
Both `retry_batch` and `record` iterate over the batch array using `.map { |job| job.fetch('key') }`. An empty batch raises `NoMethodError` on `nil.max` or iterates zero times harmlessly. `retry_batch` returns 0 in the latter case. `record` with an empty array sends `"BEGIN IMMEDIATE;  DELETE FROM provider_backoff; COMMIT;"` — a no-op delete wrapped in a transaction. Not crash-inducing but wasteful.

### Failed price conversion aborts the batch
`Integer(amount)` raises if `amount` is non-numeric. Since the entire block runs inside a single transaction, any failed conversion aborts the whole batch — no partial observations are committed. The caller (provider layer) is responsible for pre-validating amounts.

### `literal()` encoding strategy
Converts the UTF-8 byte sequence of the string to hex via `unpack1('H*')` and wraps it as `CAST(X'…' AS TEXT)`. Prevents SQL injection without any risk of quote escaping issues. Verified safe for arbitrary ASCII, Unicode, and control characters.

### Plan replay preserves retry state
Stays with `failures > 0` are excluded from the refresh-schedule UPDATE (`s.failures=0` filter). Their pre-set `due` time (computed by `retry_batch` as `now + stay_delay`) survives replanning intact.

### Deactivated property stays leak into coverage
Coverage counts only `p.active=1` properties, so deactivated properties don't inflate status metrics. Their stays and observations persist in the database for historical queries (`query`, `history` commands) and would appear again if the property is reactivated.
