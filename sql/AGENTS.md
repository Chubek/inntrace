# SQLite schema and reports

Preserve the unique stay key (property, arrival, guests, nights) and the observation key (stay ID, UTC timestamp). Existing databases contain both price history and live queue state. Schema changes must work when the worker opens a populated database.

- In `schema.sql`, store whole-stay amounts in integer EUR cents. A NULL total records a successful no-offer check. An unseen stay has no observation row. Preserve availability transitions in `price_changes` and account for upcoming UTC arrival-window boundaries in `refresh_schedule`.
- In `coverage.sql`, count active properties in the rolling arrival window. Both priced and no-offer stays count as observed. Due and awaiting-retry counts can overlap.
- In `query.sql`, select the latest observation per stay before excluding NULL totals. Interpolate P40 and P50 by arrival across the selected properties. Choose P40 only when the gap is strictly below 500 cents. Apply the threshold before rounding for display.
- In `history.sql`, select one stay before calculating changes. Group consecutive equal observations, including repeated NULLs. A price returning after a no-offer period starts a new period. Keep past arrivals and inactive properties queryable.

Use the Ruby caller’s validated numeric arguments and encoded text literals for SQL templates. For single-stay history changes, check that SQLite can use the observation primary key to read just that stay.
