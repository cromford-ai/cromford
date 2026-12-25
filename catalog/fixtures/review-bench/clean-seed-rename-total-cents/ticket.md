Rename total to totalCents in the invoice summary

The invoice summary holds cents in a variable named total, and one reader
divided it by 100 twice. Rename it so the unit is in the name. No behavior change.

