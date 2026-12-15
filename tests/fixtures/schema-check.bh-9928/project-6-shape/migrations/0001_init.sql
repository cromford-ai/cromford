-- project-6-shape fixture (BH-9928): the SQL files are the complete schema.
CREATE TABLE users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  email TEXT NOT NULL
);

CREATE TABLE report_choice (
  id INTEGER PRIMARY KEY,
  label TEXT NOT NULL
);

CREATE TABLE audit_log (
  id INTEGER PRIMARY KEY,
  user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
  action TEXT
);

CREATE UNIQUE INDEX users_email_key ON users (email);
CREATE INDEX report_choice_label_idx ON report_choice (label);
CREATE INDEX audit_log_user_id_idx ON audit_log (user_id);
