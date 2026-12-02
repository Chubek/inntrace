# Provider contracts and live validation

Only use documented endpoints with credentials issued for that use. Technical access, historical retention, and permission to use competitor prices are separate questions. Public documentation did not establish the necessary rights for a specific account. Record the written approval, rate limits, permitted fields, and retention terms before enabling a live source. If an agreement requires deleting or aggregating quotes sooner than this append-only store allows, do not enable it. Do not copy fixture credentials or demo IDs into a live survey.

## Booking.com Demand API

The [v3.3 availability reference](https://developers.booking.com/demand/docs/open-api/3.3/demand-api/accommodations/accommodations/availability) and its OpenAPI schema specify `POST /3.3/accommodations/availability`, up to 50 accommodation IDs, bearer authentication and the integer `X-Affiliate-Id` header. Set `BOOKING_TOKEN` and `BOOKING_AFFILIATE_ID`. `booking-sandbox` uses `demandapi-sandbox.booking.com`; `booking` uses `demandapi.booking.com`. Batch requests share checkout, check-in, adult count, room count, market, and currency. Set `batch_size` below 50 if your agreement, operational error rate, or account limit requires it.

The adapter uses the recommendation's `price.total.booker_currency` (documented total including extra charges) and checks that the recommended product is present and allocated to exactly the requested adults in one room. It is the provider's recommended total, not a claim that the recommendation is globally cheapest. A returned property with an explicit empty product list and no recommendation is a no-offer. Omitted properties and nonempty product lists without a matching quote are incomplete, not evidence of no availability. The API describes the endpoint as real-time; TRACE has no independent upstream collection timestamp for it. Public [Booking.com guidance on caching](https://developers.booking.com/demand/docs/migration-guide/v3/migration-faqs) advises against caching price and availability. Do not infer a historical-analysis exception; obtain written confirmation.

## SerpApi Google Hotels

Set `SERPAPI_KEY`. Use a property token from the documented [property details API](https://serpapi.com/google-hotels-property-details). Dated detail requests use `total_rate.extracted_after_taxes_fees` for the whole trip. A per-night field is never a substitute. The adapter checks successful search metadata, echoed engine, listing, dates, occupancy, market and currency. A response that explicitly returns an empty offer list with no total or featured offers records a no-offer; missing or inconsistent data do not. Verify empty-offer semantics against responses from your account before relying on them operationally.

The [Price Calendar API](https://serpapi.com/google-hotels-price-calendar-api) documents contiguous ranges of one-night arrival dates, with adults, market and currency, and may omit dates Google Hotels has no price for. A nonzero `calendar_days` opts into this endpoint when authorized. TRACE accepts only matching per-date currency and explicit after-tax totals. An omitted date or display-only price falls back to a dated one-night detail request; it is not interpolated. Review [SerpApi's terms](https://serpapi.com/legal), your account terms, and applicable upstream data-use rights. Google Hotel Prices integrations that submit a hotel's own inventory are not a competitor price feed.

For a Google-only profile with an explicit market language, TRACE sends it as `hl` and requires it to match the echoed search parameters. Verify the echo for each endpoint you enable before relying on localized collection.

By default, TRACE sets `no_cache=true`. An upstream creation time before the request was reserved is recorded as `cached` even when fetching was requested. When cache is allowed and freshness is not established by the request, TRACE reports `unknown` unless an older timestamp identifies a cache hit. Unknown results without an upstream timestamp do not advance freshness. The API may report cache hits as free; TRACE budgets them conservatively as attempts.

## SerpApi Booking.com search

The [Booking.com API](https://serpapi.com/booking-api) takes `engine=booking` with a required `q` destination rather than a property identifier. Set `SERPAPI_KEY` and a provider policy `destination` (`booking-search` only): a city, region, district, landmark or airport. Booking.com does not resolve most street addresses. Map each property to the numeric `property_id` the search returns, and review [SerpApi's terms](https://serpapi.com/legal) and your account terms as for the Google engine.

This engine is a destination search, which changes what one request can prove. A response holds the properties Booking.com ranked for that destination inside the requested window (`search_limit`, 1–100, default 25), not the listings you asked for. TRACE records a quote only for a requested `property_id` that is present, priced, and in the requested currency. A property outside the window, a property returned without `extracted_price`, and one without that currency echo are all incomplete and stay queued. The adapter therefore never records a no-offer: absence from the window is not evidence of unavailability. Use `google` or the Demand API when you need explicit no-offer observations.

The adapter requires the echoed destination, dates, adult count, one room and currency, and sends `hl` from a localized profile. It never sends `flex_window`, which would let Booking.com move the arrival in exchange for a better price. `extracted_price` is the whole-stay total for the property's cheapest matching offer; the response places taxes and fees in `extracted_taxes_and_fees` outside that total, so the quote is stored with `tax: excluded`. A per-night field is never substituted.

The policy `destination` covers the whole provider, so the target properties mapped to it must share one destination. TRACE already expects one database per provider account allocation; survey a second destination in a second database rather than widening one policy. Quota stays shared by every profile of the provider, and a destination search spends a request even when none of the mapped properties appear in the window, so check `capacity` before adding many properties to a small destination.

```json
{
  "properties": {"canal-hotel": {"booking-search": "181844"}},
  "profiles": [{"currency": "EUR", "providers": ["booking-search"]}],
  "providers": {"booking-search": {
    "destination": "Amsterdam", "search_limit": 50,
    "retention_authorized": true, "daily_requests": 100, "monthly_requests": 2000
  }}
}
```

## Other sources

| Source | Finding | What to obtain before implementing an adapter |
| --- | --- | --- |
| Tripadvisor | The public [Content API](https://tripadvisor-content-api.readme.io/reference/overview) and [location details](https://tripadvisor-content-api.readme.io/reference/location-details) support listing identity/content, not a documented dated, occupancy-specific public quote endpoint. `ruby inntrace.rb tripadvisor LOCATION_ID` (with `TRIPADVISOR_KEY`) is only a listing identity check. | Ask Tripadvisor partnership teams whether a licensed **read** feed provides competitor quote totals and history rights. A partner integration that submits inventory or links is not sufficient. |
| Lighthouse | Rate Insight is a rate-shopping candidate. Vendor public product access from the development environment was restricted or timed out; no usable feed specification, sample response, or rights were validated. | Ask for licensed API/export documentation, field coverage, occupancy and multi-night fidelity, batch limits, refresh policy, and historical-use rights. |
| RateGain | Optima is a rate-shopping candidate. Vendor pages returned access rejections in this environment; no authorized dated quote interface or sample response was verified. | Request a feed schema and test tenant. Confirm whether it returns observed whole stays rather than a nightly series, and whether your license permits retaining historical prices. |

No adapter was added for these three pricing sources. Do not substitute browser scraping or private endpoints for partner access.

## Live smoke test

1. Establish the permitted market, listing IDs, quote fields, retention, and account-level quota. For Booking, start with sandbox listings. Use a separate persistent test database, one listed property, concurrency 1, and small explicit caps. Set credentials in the process environment, not in command-line arguments.
2. Start with one tested occupancy and night count. Run `plan`, `audit` and `capacity`; then run `ingest 1`. Inspect `attempts`, `status`, and `observations` for the selected arrival. Compare expected dates, adult count, currency, charge semantics and total to an authorized reference response. Add a multi-night profile and verify the actual total is returned, not a nightly average. Check an explicit no-offer and contrast it with a missing result or a controlled error.
3. For Booking, test progressively larger batches within the allowed limit. For SerpApi, opt into a small calendar range and verify missing dates, individual currency/tax fields and cache metadata. Confirm detail requests are used for multi-night stays. For `booking-search`, add one property whose `property_id` you can see in a playground search of the same destination, and check that a property outside the `search_limit` window yields `partial` rather than a no-offer. Compare the attempt ledger with the provider's dashboard; do not generate throttling intentionally on a real account.
4. Check shutdown and restart with `work`, validate heartbeat/queue metrics and SQLite backups on the target host, then increase coverage only if `capacity` and actual billed throughput support it.

The automated suite uses offline fixtures. It does not validate live credentials, agreements, account-specific schemas or billing.
