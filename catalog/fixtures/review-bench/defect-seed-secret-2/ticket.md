# Hub ping: log the request when it fails

When the hub ping fails, the log says only "ping failed". Log the URL, the
HTTP code and the request we sent, so an operator can repeat it.
