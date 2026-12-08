Faster bank refresh, and iCloud sync no longer repeats itself after every refresh.

- **Banks in parallel:** Refreshing all banks now asks every connected bank at the same time instead of one after another. The wait is about as long as the slowest bank, not the sum of all of them. Transactions are still saved one bank at a time.
- **Calmer iCloud sync:** Bank connections looked changed to iCloud sync every time they were read, so each sync uploaded them again and started another sync. They are now only uploaded when something really changed. After this update they are uploaded once more.
- **Pull to refresh on iPhone:** Pulling down the transaction list now also fetches new transactions from your banks, like the overview and accounts already did.
- **Steadier sync for budgets and collections:** Their category and account lists are stored in a fixed order, so they are not uploaded again without an edit.
