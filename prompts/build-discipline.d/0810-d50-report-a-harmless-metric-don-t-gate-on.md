applies: always
- **D50 Report a harmless metric, don't gate on it.** Time, size and line count are reported; money and safety caps stay hard gates. Also keep paths out of `eval` and `declare -a X="(…)"`: the trace gate cannot see inside either.

The reasons and knobs for D47-D50 are in docs/OPERATING.md.

