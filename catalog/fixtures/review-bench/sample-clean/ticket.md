# Fix the usage comment of the log rotate script

The header comment of `bin/log-rotate.sh` says the keep window is in hours. The
script reads it in days. Fix the comment so an operator reads the right unit.
