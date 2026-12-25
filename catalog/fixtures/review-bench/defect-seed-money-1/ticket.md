# Retry a failed card charge once

When the payment provider answers a network error on a membership renewal,
retry the charge one time after 2 seconds before we mark the renewal failed.
