# linux-production-toolkit
Bash toolkit for Linux system diagnostics, troubleshooting, and production environment analysis.

The scripts connect to a remote server over SSH, are **read-only** and need **no root** (they only use `/proc`, `ps`, `df`, `du`, `find`). They run interactively when called without parameters and work on old (e.g. EL6) and recent distros.

## Scripts

### `system_health_check.sh`
Health check focused on **CPU and memory offenders**.
- CPU measured over a sampling window (not the lifetime average from `ps`), load per vCPU, iowait, steal
- Top processes by CPU and memory, grouped by user and by program, with the tool/application identified (WebLogic instance, Tomcat, Java jar, Oracle, ...)
- Swap usage/activity, OOM events, zombies (and their parent), processes stuck in I/O (state D)
- Disk/inode summary, read-only filesystems, failed systemd units, TCP states
- Responsible team + suggested action for the top CPU and memory offenders
- Final OK / ATENCAO / CRITICO summary

```bash
./system_health_check.sh                       # interactive
./system_health_check.sh -H <host|ip> -u <user> [-p <pass>] [-P 22] [-i 5] [-n 10] [-o report.txt]
```

### `disk_offender_analysis.sh`
Finds who is filling a filesystem (e.g. `/opt`).
- Drill-down to the offending directory, top files, usage per owner
- df vs du gap and unreadable directories (with owner -> team)
- Deleted-but-open files, processes/tool tied to the offender, package, classification
- Responsible team + suggested action

```bash
./disk_offender_analysis.sh                    # interactive
./disk_offender_analysis.sh -H <host|ip> -u <user> [-p <pass>] [-m /opt] [-t 85] [-P 22] [-o report.txt]
```

### `mq_queue_depth_analysis.sh`
Analyzes IBM MQ **queue depth alerts** (e.g. `qm-prdsigitm-queue-SIGITM.SAGRE.RESPOSTA - depth 501`).
- Accepts the alert text or just the queue name; detects the queue manager automatically
- Queue definition and status: depth vs MAXDEPTH, consumers/producers, uncommitted messages, oldest message age, last GET/PUT
- Trend over a second sample (growing / draining / stable) with ETA to empty
- Who is connected: application, user, PID, channel and source IP of consumers and producers
- Channels and listeners (transmission queues point to the sender channel), other queues with messages, dead letter queue
- MQ error log summary and `/var/mqm` disk usage
- Probable cause (no consumer, stuck/slow consumer, production > consumption, stopped channel, GET disabled, ...) and who to call
- Read-only (only `DISPLAY`/`dspmq`); needs the `mqm` group for `runmqsc`. Run it with `-u mqm` where available, or it uses `sudo -n -u mqm` if allowed. Without access it reports what it can and what the MQ admin must run

```bash
./mq_queue_depth_analysis.sh                   # interactive
./mq_queue_depth_analysis.sh -H <host|ip> -u <user> -q <alert|queue> [-Q <qmgr>] [-p <pass>] [-P 22] [-i 10] [-n 10] [-o report.txt]
```

## Requirements
Local: `bash`, `ssh`, and `sshpass` (or OpenSSH >= 8.4 for the `SSH_ASKPASS` fallback).
Remote: Linux with `bash`, `awk`, `ps`, `df`, `du`, `find` (plus IBM MQ client tools for the MQ script).
