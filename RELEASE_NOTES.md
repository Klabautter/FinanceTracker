Live Apple Wallet and notification Shortcuts capture, plus broader CSV and PDF statement imports.

- **Apple Wallet & notification Shortcuts:** Record card payments instantly via Apple Shortcuts (`Record Wallet Payment` App Intent) from Apple Pay NFC automations or iOS notification triggers, with automatic account matching and reconciliation once the booked bank or CSV/PDF entry arrives.
- **Broader CSV & card exports:** Automatic detection now handles multi-currency card exports (`Transaction currency amount`, `Card currency`, `Merchant Type` such as `InWalletPOS`, `OutOfWalletPOS`, and `Online`), additional German/English column names, ISO-8601 fractional timestamps, English month-first dates, and Swiss thousands separators.
- **Multi-page PDF statements:** Continuation pages without repeated table headers are now imported reliably while skipping unrelated summary or appendix pages, and accounting parentheses like `(120.50)` are recognized as negative amounts.
