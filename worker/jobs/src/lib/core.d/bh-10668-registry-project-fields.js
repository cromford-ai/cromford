// core.d/bh-10668-registry-project-fields.js — seven optional per-project
// facts on the registry project row, all TEXT, NULL = not set (the reader
// bin/fleet-conf.sh answers rc 1, never a default). Format and checks:
// PROJECT_FIELD_SPECS in src/routes/registry.js. No index: registry_projects
// is read whole by readAll (about 25 rows, one per project) and written by
// its primary key.
export const ADDED_COLUMNS = {
  registry_projects: [
    ["board_base_env", "TEXT"], ["board_token_env", "TEXT"], ["ticket_key_prefix", "TEXT"],
    ["board_ui_path", "TEXT"], ["requester_side", "TEXT"], ["self_actor", "TEXT"], ["short_name", "TEXT"],
  ],
};
