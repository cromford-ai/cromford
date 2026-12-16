// Check tools (BH-8961): run one command on a fleet pool box instead of on the
// Mac. run_check queues it through POST /api/coord/checks (the console's coord
// proxy, the same signed-in session as every MCP call; the proxy stamps the
// actor). The box that owns the project claims it, clones the ref, runs the
// command in the cromford-tests image and posts rc and the log tail.
// check_result reads GET /api/coord/checks/<id>.
import { forward } from '../lib/tools.mjs';
import { checkArgs } from './lib/schema.mjs';

const obj = (properties, required) => ({ type: 'object', properties, required, additionalProperties: false });
const str = (maxLength) => ({ type: 'string', minLength: 1, maxLength });
const int = (minimum, maximum, def) => ({
  type: 'integer', minimum, ...(maximum === undefined ? {} : { maximum }), ...(def === undefined ? {} : { default: def }),
});

// The ticket's input contract. The jobs worker decides: it fills an omitted
// cpus or timeout_s from the rows checks.cpus_default and
// checks.timeout_default_s, and refuses a value outside checks.cpus_max,
// checks.timeout_min_s and checks.timeout_max_s. The `default` annotations
// document those rows' seeds; this tool never sends a value the caller omitted.
const RUN = obj({
  project: str(100),
  ref: str(200),
  command: str(2000),
  cpus: int(1, 8, 4),
  timeout_s: int(60, 3600, 1500),
}, ['project', 'ref', 'command']);
const RESULT = obj({ check_id: int(1) }, ['check_id']);

export const tools = [
  {
    name: 'run_check',
    description: 'Run one shell command (a test run, a typecheck, a build) for a project on a fleet pool box, ' +
      'instead of running heavy verification on this Mac. Pass project, ref (a branch, tag or commit sha) and command ' +
      '(one line, run from the repo root inside the cromford-tests container); cpus 1-8 (default 4) and ' +
      'timeout_s 60-3600 (default 1500) are optional. The same project, ref and command return the first check and ' +
      'never run twice, so pass a commit sha as ref to run again after a push. ' +
      'Returns { check_id, status: "queued" }; poll check_result with that check_id.',
    kind: 'write',
    inputSchema: RUN,
    precheck: checkArgs(RUN),
    handler: (args, ctx) => forward(ctx, 'POST', '/api/coord/checks', args),
  },
  {
    name: 'check_result',
    description: 'Read the result of a run_check. Pass check_id. Returns status (queued: no box free yet, running, ok, ' +
      'failed or timeout), rc, sha, started_at, finished_at, box, log_tail (the last 80 lines), detail and artifact. ' +
      'For the full log, call fetch_artifact with the project, build_id and name in artifact.',
    kind: 'read',
    inputSchema: RESULT,
    precheck: checkArgs(RESULT),
    handler: (args, ctx) => forward(ctx, 'GET', `/api/coord/checks/${args.check_id}`),
  },
];
