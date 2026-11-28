Smarter automatic CSV, Excel and PDF statement detection, automatic target account matching, and clearer import feedback.

- **PDF card statements:** Fixed automatic table extraction for multi-line card statements (such as crypto cards with secondary token amounts below the fiat amount and top-aligned multi-line descriptions). Embedded original currency amounts are now captured automatically, and merchant names strip trailing location/card metadata.
- **Content-based column detection:** Tables with unfamiliar or non-English column headers are now detected automatically from their column values when date and amount columns are unambiguous. Ambiguous or unsupported files are rejected with a clear explanation instead of an empty manual mapping form.
- **Automatic target account matching:** Imported files are automatically matched to the right active account when card/IBAN last digits or account names uniquely identify it.
- **Import result summary:** Completed imports now display the target account and the booked date range of the imported transactions so older statement months are immediately clear.
