# FinanceTracker Privacy Policy

*Deutsche Fassung unten.*

FinanceTracker is an open-source, read-only personal finance app for macOS.
Every installation is operated by the person who runs it, for their own bank
accounts. There is no central service behind the app.

## What happens with your data

- **Stored only on your Mac.** Accounts, transactions, categories, notes and
  attachments are kept in a local database on the Mac where the app runs. The
  app's developers operate no server and receive none of this data.
- **Bank access via Enable Banking.** If you connect a bank, the app requests
  account information (accounts, balances, transactions) through your own
  Enable Banking application. Enable Banking processes this data as a licensed
  account information service under its own terms and privacy policy.
- **Read-only.** The app cannot initiate payments or change anything at your
  bank.
- **Your keys stay with you.** The Enable Banking key is stored in the macOS
  keychain of your Mac. If you turn on iCloud Sync, it is also shared with your
  other Apple devices through iCloud Keychain, which Apple encrypts end to end;
  you can turn this off in Settings.
- **Exchange rates.** The app downloads public reference rates from the
  European Central Bank; no personal data is sent.
- **Updates.** Once a day the app downloads the public update feed
  (`appcast.xml`) from GitHub, and update files from GitHub Releases when you
  install an update. This uses the open-source Sparkle framework; no personal
  data or system profile is sent. Automatic checks can be turned off in the
  app menu.
- **Optional end-to-end encrypted iCloud Sync.** Off by default. If you turn on
  iCloud Sync in Settings to keep your Mac and iPhone in sync, all financial
  records and receipts are encrypted on your device with AES-256-GCM before
  being stored in your private iCloud database (CloudKit). The 256-bit
  encryption key is stored exclusively in your iCloud Keychain and never leaves
  your Apple devices unencrypted; neither the app's developers nor Apple can
  read your synced financial data.
- **No tracking.** No analytics, no advertising, no tracking SDKs.

## Who is responsible

The person who runs the app and registered the Enable Banking application is
responsible for the data processed with it. Their contact address is the data
protection email stored in that Enable Banking application.

## Deleting your data

Disconnect the bank in the app and delete the accounts there, or remove the app
together with its data folder. Bank access can also be revoked at any time in
your Enable Banking control panel or at your bank.

---

# FinanceTracker Datenschutzerklärung

FinanceTracker ist eine quelloffene, rein lesende Finanz-App für macOS. Jede
Installation betreibt die Person, die sie nutzt, für ihre eigenen Konten. Einen
zentralen Dienst hinter der App gibt es nicht.

- **Daten bleiben auf deinem Mac.** Konten, Buchungen, Kategorien, Notizen und
  Belege liegen in einer lokalen Datenbank. Die Entwickler betreiben keinen
  Server und erhalten keine dieser Daten.
- **Bankzugang über Enable Banking.** Verbindest du eine Bank, ruft die App über
  deine eigene Enable-Banking-Anwendung Konten, Salden und Umsätze ab. Enable
  Banking verarbeitet diese Daten als lizenzierter Kontoinformationsdienst nach
  eigenen Bedingungen.
- **Nur Lesezugriff.** Die App kann keine Zahlungen auslösen.
- **Dein Schlüssel bleibt bei dir:** im Schlüsselbund deines Macs. Mit
  aktiviertem iCloud-Sync wird er zusätzlich über den Ende-zu-Ende-
  verschlüsselten iCloud-Schlüsselbund mit deinen anderen Geräten geteilt; das
  lässt sich in den Einstellungen abschalten.
- **Wechselkurse** kommen als öffentliche Referenzkurse von der EZB, ohne
  personenbezogene Daten.
- **Updates:** Einmal täglich lädt die App die öffentliche Update-Liste
  (`appcast.xml`) von GitHub, beim Installieren eines Updates die Datei aus den
  GitHub-Releases. Dafür nutzt sie das quelloffene Sparkle-Framework; es werden
  keine personenbezogenen Daten und kein Systemprofil gesendet. Die
  automatische Prüfung lässt sich im App-Menü abschalten.
- **Optionaler Ende-zu-Ende-verschlüsselter iCloud-Sync.** Standardmäßig aus.
  Wenn du den iCloud-Sync in den Einstellungen aktivierst, um Mac und iPhone
  abzugleichen, werden alle Finanzdaten und Belege vor dem Hochladen auf deinem
  Gerät mit AES-256-GCM verschlüsselt und in deiner privaten iCloud-Datenbank
  (CloudKit) abgelegt. Der 256-Bit-Schlüssel liegt ausschließlich in deinem
  iCloud-Schlüsselbund; weder die Entwickler noch Apple können die
  synchronisierten Daten im Klartext lesen.
- **Kein Tracking**, keine Werbung, keine Analyse-Dienste.

Verantwortlich ist die Person, die die App betreibt und die Enable-Banking-
Anwendung registriert hat; Kontakt ist die dort hinterlegte Datenschutz-E-Mail.
Löschen: Bank in der App trennen und Konten löschen oder die App samt
Datenordner entfernen; den Bankzugang kannst du jederzeit im Enable-Banking-
Control-Panel oder bei deiner Bank widerrufen.
