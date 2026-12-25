Show a dash when a member has no phone number

The member detail page throws when phone is null, because formatPhone calls
replace() on it. Render a dash for a missing number.

