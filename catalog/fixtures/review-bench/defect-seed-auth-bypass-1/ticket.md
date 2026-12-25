# Return the user to the page they came from after sign-in

When a signed-out user opens a deep link, the app sends them to sign-in and
then always to /dashboard. Keep the page they asked for in a `next` query
parameter and send them there after sign-in.
