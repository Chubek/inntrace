# Collection libraries

store.rb plans rolling stay combinations, selects due batches, commits observations and refresh times, and reports nightly prices, per-stay changes and preset coverage. provider.rb handles dated quote requests, gzip and malformed responses, HTTP failures and exact conversion to EUR cents, and describes each supported provider and its credential state. The root command coordinates persisted request quotas and the worker lock.
