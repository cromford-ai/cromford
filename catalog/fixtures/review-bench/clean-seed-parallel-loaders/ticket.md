Load the dashboard counts in parallel

The dashboard awaited three independent count reads one after the other. Run
them with Promise.all. Same queries, same result.

