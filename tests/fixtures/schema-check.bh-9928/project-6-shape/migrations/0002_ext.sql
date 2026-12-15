/* the clones the 2026-11-23 review found */
CREATE TABLE IF NOT EXISTS report_choice_ext (
  id INTEGER PRIMARY KEY,
  choice_id INTEGER REFERENCES report_choice(id),
  note TEXT
);
CREATE TABLE `report_choice_ext2` (
  id INTEGER PRIMARY KEY,
  choice_id INTEGER,
  weight REAL
);

CREATE INDEX report_choice_ext_choice_id_idx ON report_choice_ext (choice_id);
CREATE INDEX report_choice_ext2_choice_id_idx ON `report_choice_ext2` (choice_id);
