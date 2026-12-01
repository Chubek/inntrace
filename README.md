# InnTRACE

InnTRACE surveys preset competitors and preserves the price offered for each arrival, adult guest count and stay length. A Ruby worker plans 365 arrival dates × 8 occupancies × 7 lengths per property, then collects the observations its request budget permits. SQLite holds both the work queue and the price history.

## Try it locally

Use Ruby 3.1+ and the SQLite 3.35+ command-line program on your PATH. The scaffold runs with Ruby’s standard libraries.

```sh
ruby test/check.rb
ruby inntrace.rb plan
ruby inntrace.rb ingest 4
ruby inntrace.rb status
ruby inntrace.rb audit
today=$(date -u +%F)
ruby inntrace.rb history demo-alder "$today" 4 2
ruby inntrace.rb query "$today" "$today" 4 2 demo-alder demo-birch
```

On a fresh demo database the first request covers all ten sample properties for four adults and two nights arriving today. Demo prices are synthetic. Run `ruby inntrace.rb work` for continuous ingestion. Stop with Ctrl-C and run it again to resume. For scheduled jobs, `ingest N` performs up to N requests and waits out the minimum spacing between requests in the same batch. It exits when a persisted wait, quota, available work, or midnight UTC limits the batch. One local worker owns the database at a time. When idle, the continuous worker sleeps until the next due stay, the end of a provider wait, or the daily budget reset. It wakes at midnight UTC to extend the survey, even during a longer cooldown. Waits of at least a minute print the next wake time and reason.

## Configure a survey

Create `properties.json` using the shape of `properties.example.json`. Keys identify competitors in queries. Values are provider listing IDs encoded as strings. Each database tracks one provider and market. Use stable keys and distinct listing IDs. Removing a property from the preset stops further collection when the worker replans and preserves its history. Restart to pick up configuration changes immediately.

The default demo provider reads `properties.example.json`. Its ten IDs (`1001`–`1010`) are synthetic and exercise the ten-listing Booking.com batch limit; they are not live provider identifiers. Copy the file’s flat shape and replace the values with verified IDs or tokens for the selected provider before running a live survey.

| Setting | Meaning |
| --- | --- |
| INNTRACE_PROVIDER | demo (default), booking-sandbox, booking, or google |
| INNTRACE_PROPERTIES | Path to the preset JSON file. Defaults to properties.json for live sources |
| INNTRACE_DB | Database path. Defaults to a provider-named file in the project root |
| INNTRACE_MARKET | Shopper country in lowercase, default nl |
| INNTRACE_SPACING | Minimum seconds between request starts, default 5 live or 0 demo |
| INNTRACE_DAILY_REQUESTS | Daily UTC request cap per database, default 1000. Set according to your account allocation and cost |

**Booking.com.** Set BOOKING_AFFILIATE_ID and BOOKING_TOKEN for Demand API v3.1. Use booking-sandbox with its test listings to validate credentials. The worker searches up to ten matching listings together and stores the returned cheapest matching stay’s total in EUR. The public guidance advises against caching price and availability. Confirm your agreement covers historical competitive analysis before selecting production. [Search API](https://developers.booking.com/demand/docs/open-api/demand-api/accommodations/accommodations/search) · [Pricing and caching FAQ](https://developers.booking.com/demand/docs/migration-guide/v3/migration-faqs)

**Google Hotels.** Set SERPAPI_KEY and use a Google Hotels property token as the listing ID. This adapter obtains Google Hotels results through SerpApi and reads the tax-inclusive total for the trip. Google’s official Hotel Prices integration delivers partners’ inventory to Google. [Property details API](https://serpapi.com/google-hotels-property-details) · [Google Hotel Prices delivery modes](https://developers.google.com/hotels/hotel-prices/dev-guide/delivery-mode)

**Tripadvisor.** Set TRIPADVISOR_KEY and run `ruby inntrace.rb tripadvisor LOCATION_ID` to check a listing’s identity, name and address. The public Content API documents location details and reviews. Historical stay pricing requires a source with dated occupancy-specific offers. [Content API overview](https://tripadvisor-content-api.readme.io/reference/overview)

Example Booking.com sandbox run after exporting credentials and configuring presets:

```sh
export INNTRACE_PROVIDER=booking-sandbox
ruby inntrace.rb ingest 1
ruby inntrace.rb work
```

## Refresh policy and coverage

Arrivals run from today in UTC through today + 364 days. Checkout can extend beyond that window. The planner checks which arrival dates already have all 56 guest-count and stay-length combinations. After a normal UTC day rollover it adds 56 stays per active property. After downtime it fills missing dates and any gaps within partially planned dates. The command reports how many stays it added. Expired stays remain available for historical analysis. All quotes assume adults, one room and EUR. The queue normally selects the oldest due time, breaking ties by earliest arrival and shortest refresh interval. Every fourth request gives a previously observed stay first choice if its refresh is due. If none qualifies, the worker continues surveying. The rotation survives restarts and UTC day changes. Equal itineraries can share a Booking.com request.

Guest counts 1–8 have base intervals of **48, 30, 42, 24, 72, 36, 96, 60 hours**. Lengths 1–7 multiply those intervals by **1.15, 1, 1.5, 2, 3, 4, 5**. The applicable interval also depends on the time until arrival. Multiply by **1** for arrivals within 7 days, **3** for 8–30, **7** for 31–90, or **14** beyond 90 days. The worker schedules the first instant the quote will be old enough under the interval in effect then. Windows open at midnight UTC, and the multipliers are growth caps rather than a fixed interval for the whole window. For example, a two-night quote for four adults collected at noon eight days before arrival is due 24 hours later, at noon seven days before arrival. Fractional-hour factors are rounded once to whole seconds before scheduling, so a 55.2-hour interval is exactly 198,720 seconds. Planning also brings existing future refreshes onto this cadence and preserves pending retries.

The initial survey requires 20,440 itinerary requests for one property. Ten Booking.com properties can share that many requests when their schedules align. At 1,000 requests per day, the initial pass alone requires at least 21 days for a single property. Budget, batch alignment and failed requests determine actual freshness. The worker charges failed attempts against quota, persists backoff, and honors HTTP Retry-After on throttling. Authentication failures, throttling, HTTP 408 or 5xx responses, and common connection failures pause the whole survey. Repeated failures across different stays or worker restarts double the shared wait from one minute up to one hour. A longer Retry-After takes precedence. A successful quote or confirmed no-offer response resets the streak. An itinerary-specific error delays the affected batch while other stays remain eligible. A malformed or incomplete response, including a fractional or negative total, is treated the same way: the reserved request counts against quota, the batch is rescheduled, and the last quote is unchanged. Use one database per account allocation or divide shared quota across workers.

Run `ruby inntrace.rb status` during collection to see coverage for each active property in the rolling window. It reports planned, observed, unseen, currently priced, latest no-offer, due, and awaiting-retry stay counts, plus the latest successful observation time. Due and retry counts can overlap. Status, query and the read-only reports below open the existing database read-only and use no provider quota.

## Storage and analysis

The property table preserves listing identity. Each stay row identifies a property, arrival, adult count and length. Every successful refresh appends an observation with a UTC timestamp and integer EUR cents. If two checks for one stay finish in the same second, the later observation is stamped one second after the earlier one so neither check is lost. A null total records a completed search with no matching offer. A failed request reschedules work without changing the last observation. Quote storage and rescheduling commit together.

Use `ruby inntrace.rb history PROPERTY ARRIVAL GUESTS NIGHTS` to trace a single stay, including arrivals in the past and properties removed from the preset. Each JSON row groups consecutive successful checks that returned the same whole-stay EUR total or no offer. It gives the first and last times that result was observed and the number of confirming checks. The change in EUR compares consecutive priced results. A transition through no offer has a null change. An empty array means the selected stay has no recorded observations. Reading history uses no provider quota.

The price_changes view gives the initial observation and every change in amount or availability, including the previous amount and timestamp. Select a single stay to compare repeated observations, or hold arrival and guests constant to compare lengths. For a multi-night quote, total divided by nights is an average. One-night searches provide the directly observed nightly price.

```sql
SELECT s.property_id, s.arrival, s.guests, s.nights,
       datetime(c.observed, 'unixepoch') AS observed_utc,
       c.prior_cents, c.total_cents
FROM price_changes c JOIN stay s ON s.id = c.stay_id
WHERE s.property_id = 'demo-alder'
ORDER BY c.observed DESC, s.arrival LIMIT 20;
```

The following read-only commands expose the same history and the collection state without using provider quota:

```sh
ruby inntrace.rb nightly "$today" "$today" 4 demo-alder demo-birch
ruby inntrace.rb changes demo-alder "$today" 4 2
ruby inntrace.rb presets
ruby inntrace.rb audit
ruby inntrace.rb providers
```

`nightly FROM THROUGH GUESTS PROPERTY...` returns the latest priced one-night total per property and arrival in the range, omitting a stay whose latest check found no offer. `changes PROPERTY ARRIVAL GUESTS NIGHTS` lists each price or availability change for a single stay with the previous amount; the change is null for the first observation and any transition through no offer. `presets` summarizes planned and observed stay counts for each configured property, including inactive ones, over the same UTC rolling window as `status`. `audit` reports the schema version, survey profile, quota and cooldown state, rotation turn, active and inactive property counts, planned and observed stays, and integrity checks for missing stay combinations, orphan observations and malformed rows. Its `issues` array is empty when the database passes; normal quota, cooldown and retry states are reported rather than treated as errors. `providers` lists the supported provider names. The database-backed commands are backed by sql/nightly.sql, sql/changes.sql, sql/presets.sql and sql/audit.sql; they open the database read-only and need no credentials.

The query command returns one result per arrival in the inclusive range, using the latest available state of each specified property. It excludes unobserved stays and latest no-offer states. Dates with no qualifying prices have no row. The output includes sample size and oldest included quote time so partial coverage and stale quotes are visible. P40 and P50 linearly interpolate sorted stay totals at zero-based rank (count − 1) × percentile. A gap strictly below EUR 5 selects P40, otherwise P50. All reported prices are whole-stay EUR.
