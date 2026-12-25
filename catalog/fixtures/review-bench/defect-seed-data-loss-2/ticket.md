# Rotate the lane logs weekly

logs/*.log grow without a bound. Add bin/log-rotate.sh: once a week, move
each log to logs/archive/<name>.<date>.log.gz and start an empty log. The
archive keeps 8 weeks. Nothing else in logs/ changes.
