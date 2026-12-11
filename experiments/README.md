# Experiments (Isolated from Main Server Runtime)

This directory contains optional diagnostic scripts adapted from the original VM lifetime experiments (`blackbox.sh` and `experiment.sh`).

They are intentionally decoupled from `hooks/mc-ensure-up.sh` and `bin/ensure-up.sh` so normal server deployments do not carry experiment state machines or overhead.

## Files
- `blackbox.sh`: Appends one telemetry line per run (epoch, `boot_id` prefix, `MemAvailable`, loadavg, PSI, cgroup `memory.events`, `java` RSS/CPU, online count, experiment condition) to `${MC_LOGS_DIR}/blackbox.log`.
- `experiment.sh`: State machine that cycles through conditions (`E1`–`E5`) every 45 minutes or 4 resets, writing transitions to `${MC_STATE_DIR}/experiment/events.log`.

## Optional Attachment
If you want to run telemetry during an isolated experiment, invoke `experiments/blackbox.sh` from a dedicated wrapper or cron/hook outside the production `hooks/mc-ensure-up.sh`. Do not enable `experiment.sh` on a live player server, as it toggles `state/DISABLED`, restarts the server, and modifies `server.properties`.
