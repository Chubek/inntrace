# Collection libraries

## Provider responses

- Preserve arrival, checkout, adult count, room count, market and currency when building a request. Booking.com can batch up to ten properties with the same itinerary. The Google Hotels adapter uses one SerpApi property token per request.
- Return a result keyed by each requested listing ID. A numeric value is a whole-stay price in integer EUR cents. Use nil only for a successful, complete search that found no offer. Reject malformed or incomplete responses, including fractional, negative or out-of-range cent values, before recording the batch.
- Keep provider-wide failures distinct from itinerary-specific errors. Shared backoff persists across properties and restarts, honors a longer Retry-After, and resets on a successful batch, including a confirmed no-offer result.

## Planning and persistence

- Keep each property key tied to its listing within the database’s provider and market profile. Deactivating a property should stop collection and preserve its observations.
- Plan all 56 occupancy and length combinations per arrival, from today through today + 364 days in UTC. Fill gaps on restart or reactivation. Preserve existing observations and pending retry deadlines during replanning.
- Preserve the reserved refresh turn while selecting due work. When changing cadence, check both the guest and length weights in `store.rb` and the arrival windows in `sql/schema.sql`.
- Commit each successful batch’s observations, next due times and failure resets together. Use `Store#literal` for external text passed to SQLite.
- Validate external dates, presets, batch limits and prices at the Store boundary. A same-second refresh must append a distinct observation with a monotonic UTC second; do not overwrite history.
- Keep `audit` read-only: report normal quota, cooldown and retry state without treating it as an error, and flag missing combinations, orphan observations and malformed rows.
