applies: always
- **D12 Completeness is earned.** Any cap, `take`, cursor, failed sub-read, or skipped record propagates an explicit incomplete/deferred flag into the result and the UI copy; capped work is persisted and drained later (defer, never drop), drain math from raw pre-filter counts; never claim an exact count you didn't measure.
