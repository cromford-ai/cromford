applies: always
- **D55 Do not add logic to a hotspot file when a module for that concern exists.** Put it in the module, or in a new module that the hotspot calls in one line. The plan lists every hotspot file it names under `## Shared files`, one line each, with a reason (plan-contract §11). The plan gate flags a hotspot that is named and not listed.

