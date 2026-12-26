# FinanceTracker

A private, read-only personal finance app for macOS. Your bank data stays on
your Mac: there is no server, no account and no tracking.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Screenshots/overview-dark.png">
  <img src="Screenshots/overview-light.png" alt="Overview with monthly spending, income, balance and forecast">
</picture>

The app is available in English and German and follows your Mac's language.
Screenshots show made-up demo data.

## Features

- **Bank sync via Enable Banking** (PSD2, read-only) for thousands of European
  banks, using your own free Enable Banking application. Connected banks
  refresh automatically while the app runs, and you are reminded before a
  bank's access expires. The app cannot make payments.
- **Statement import** accepts CSV, TSV, Excel (.xlsx), PDF and supported
  plain-text statements in German and English. Choose one account per file.
  The preview lets you correct column assignments, resolve ambiguous dates
  and decimal separators, and inspect all transactions before saving.
  Scanned PDF pages use on-device text recognition and require review.
  When balances disagree, the app flags the difference and holds back the
  reported balance. The importer checks for duplicates and can match a
  pending card payment to its final charge using a reliable transaction ID.
- **Automatic categories** from merchant rules, a built-in merchant list and,
  if available on your Mac, Apple's on-device model. Your own rules always win.
- **Overview and analysis**: monthly spending, cashflow, categories and top
  merchants. Accounts keep their own currency; totals convert foreign
  transactions at the ECB rate of their booking day.
- **Total balance** across all accounts with a per-account split, using the
  balance reported by your bank or statement. Accounts without a balance can
  be given one directly in the list, single accounts can be left out of the
  total, and accounts you no longer use can be hidden from the list.
- **Monthly plan**: choose how much you want to spend, or let a regular salary
  set it, and see what is left after spending and open recurring payments.
- **Budgets, recurring payments and collections** (trips, projects, shared
  expenses).
- **Backups** as a single `.ftbackup` file, plus CSV export.
- Automatic updates via Sparkle.

## Screenshots

| Transactions | Analytics |
|---|---|
| <picture>  <source media="(prefers-color-scheme: dark)" srcset="Screenshots/transactions-dark.png">  <img src="Screenshots/transactions-light.png" alt="Transaction list with categories"></picture> | <picture>  <source media="(prefers-color-scheme: dark)" srcset="Screenshots/analytics-dark.png">  <img src="Screenshots/analytics-light.png" alt="Cashflow and spending by category"></picture> |
| **Budgets** | **Recurring** |
| <picture>  <source media="(prefers-color-scheme: dark)" srcset="Screenshots/budgets-dark.png">  <img src="Screenshots/budgets-light.png" alt="Budgets with progress and forecast"></picture> | <picture>  <source media="(prefers-color-scheme: dark)" srcset="Screenshots/recurring-dark.png">  <img src="Screenshots/recurring-light.png" alt="Fixed costs and planned income"></picture> |

## Install

1. Download the latest `FinanceTracker-x.y.z.zip` from
   [Releases](https://github.com/Klabautter/FinanceTracker/releases) and move
   the app to *Applications*.
2. Open it. Since 0.5.1 the app is signed with an Apple Developer ID and
   notarized by Apple, so macOS opens it without a warning.
3. Updates are offered inside the app afterwards.

Requires macOS 15 or later.

## Connecting a bank

The app guides you through it under *Accounts → Add Data Source → Connect Bank
Account*: create a free application in the
[Enable Banking control panel](https://enablebanking.com/cp/applications),
link your own accounts there, then load the downloaded key file into the app.
The key is stored in your macOS keychain. If you turn on iCloud Sync, it is also
shared with your other devices through iCloud Keychain; you can turn that off in
Settings.

## Building from source

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project FinanceTracker.xcodeproj -scheme FinanceTracker -destination 'platform=macOS' build
```

Tests:

```bash
xcodebuild test -project FinanceTracker.xcodeproj -scheme FinanceTracker -destination 'platform=macOS' -skip-testing:FinanceTrackerUITests_macOS
```

The README screenshots come from a debug-only launch mode that fills a
separate, temporary database with made-up demo data:

```bash
Scripts/mac-ui-tests.sh -only-testing:FinanceTrackerUITests_macOS/VisualQAUITests/testCaptureReadmeScreenshots
```

## Privacy and terms

[Privacy policy](PRIVACY.md) · [Terms of use](TERMS.md)

## License

[MIT](LICENSE)
