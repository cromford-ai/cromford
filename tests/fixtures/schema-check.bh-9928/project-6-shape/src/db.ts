// fixture code (BH-9928): raw SQL reads and writes
export const w_users = "INSERT INTO users (id) VALUES (?)";
export const r_users = "SELECT * FROM users WHERE id = ?";
export const w_report_choice = "INSERT INTO report_choice (id) VALUES (?)";
export const r_report_choice = "SELECT * FROM report_choice WHERE id = ?";
export const w_audit_log = "INSERT INTO audit_log (id) VALUES (?)";
export const r_audit_log = "SELECT * FROM audit_log WHERE id = ?";
export const w_report_choice_ext = "INSERT INTO report_choice_ext (id) VALUES (?)";
export const r_report_choice_ext = "SELECT * FROM report_choice_ext WHERE id = ?";
export const w_report_choice_ext2 = "INSERT INTO report_choice_ext2 (id) VALUES (?)";
export const r_report_choice_ext2 = "SELECT * FROM report_choice_ext2 WHERE id = ?";
