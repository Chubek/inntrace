# Collection libraries

store.rb validates presets and UTC dates, plans rolling stay combinations, selects due batches, commits exact integer-cent observations with monotonic UTC seconds, and reports nightly prices, per-stay changes, preset coverage and database audits. provider.rb handles dated quote requests, gzip and malformed responses, HTTP failures and exact conversion to EUR cents, and describes each supported provider and its credential state. The root command coordinates persisted request quotas, the worker lock and read-only reports.
