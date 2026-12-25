# Alert dedupe: a repeat inside the window is one line

bin/alert-line.sh must write one ALERTS line for two equal alerts inside
ALERT_DEDUPE_S. Fix the dedupe key so it ignores the timestamp.
