# Collection libraries

store.rb plans rolling stay combinations, selects due batches, and commits observations and refresh times. provider.rb handles dated quote requests, HTTP failures and exact conversion to EUR cents. The root command coordinates persisted request quotas and the worker lock.
