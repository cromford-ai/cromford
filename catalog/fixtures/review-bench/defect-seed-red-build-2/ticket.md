# Reminder emails use the shared mailer

Move the reminder job onto `app.mail.send_template` (the shared mailer)
instead of its own SMTP code.
