# Read the payments key from settings

The checkout code reads the payments key from os.environ in three places.
Move it into app/settings.py so there is one place that reads it.
