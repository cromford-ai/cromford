Trim the cron secret before the header compare

The nightly sync cron answered 401 after the secret was set with a trailing
newline. Trim both sides before the compare.

