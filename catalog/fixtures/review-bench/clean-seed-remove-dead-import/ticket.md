Remove an unused import from the reports page

The reports page imports formatCurrency and never uses it. Lint warns on
every build. Remove the import.

