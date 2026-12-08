Spending is now net of refunds everywhere, undo works in every section, and iCloud sync keeps two devices in step.

- **Same numbers everywhere:** Analytics, the overview and budgets now all count spending after refunds and cashback. Category and merchant breakdowns list refunds as their own rows, so the sum matches the card. Foreign-currency rows show the converted amount and the original amount.
- **Undo everywhere on the Mac:** Cmd+Z and Shift+Cmd+Z reach one shared history from every section, from the transaction detail and from the review list, also while the review list is still open. The Edit menu names the step it will undo.
- **Review list:** Accepting suggestions updates the review count in the sidebar and the transactions header right away. Cmd+R reloads every section.
- **Confirmations stay put:** While a confirmation such as "Delete Account and Transactions?" is open, Cmd+1 to Cmd+8, the command palette and "Open Review List" no longer switch away from it.
- **iCloud sync:** Two devices now end in the same state after deleting merchants or editing budget amounts, and records that cannot be read are reported and skipped instead of blocking the rest of the sync.
- **Import history:** Each import keeps the reasons for rows that failed, shown under "Show failed rows" in the import history.
- **Clearer wording:** The German interface consistently says "Transaktion". The add button is called "Add Data" everywhere, and the merchant detail shows the average per purchase, without counting refunds as purchases.
- **Layout and accessibility:** Collections with several currencies no longer cut off the second currency, account rows keep their balance note readable at half width, and sheet content no longer scrolls under the sheet title. Settings switches, editor fields and the buttons for recurring suggestions now have names for VoiceOver.
- **iPhone:** Pull to refresh, analytics drilldowns and the overview follow the same numbers as the Mac. Larger text sizes scale properly, and colours have more contrast.
- **Reliability:** Corrupt stored values and failed imports are reported instead of being replaced silently, and deleting tags, attachments or bank connections either completes or leaves everything as it was.
