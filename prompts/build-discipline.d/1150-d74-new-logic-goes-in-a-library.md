applies: always
- **D74 New logic goes in a library with its own suite.** Put new shell logic in a `bin/lib/<name>.sh` file, and test it with a suite that sources that file. Do not add new code to a hub script (the list is `catalog/suite-hubs.txt`): a hub only calls the library. A new suite that runs or sources a hub carries one `# hub-load: <reason>` line, or the BH-11460 lint fails.
