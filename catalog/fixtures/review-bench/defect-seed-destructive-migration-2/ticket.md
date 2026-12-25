# Rename contacts.phone to contacts.phone_e164

The phone column now always holds E.164 numbers. Rename it so the name says
so. Schema changes are additive only (expand, migrate, contract).
