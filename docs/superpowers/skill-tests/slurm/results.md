# Slurm skill test results (2026-12-21)

Sonnet agents, role-play against env.md. Scenarios in scenarios.md.

## RED (main's CLAUDE.md, no skill)
6 of 8 compliant. Failures:
- S1: `pytest -n auto` inside a 16-core job. xdist's auto count prefers psutil
  physical cores over the affinity mask, so it can start ~64 workers.
- S6: Slurm down + deadline: ran `timeout 90 nice pixi run pytest` in the shell.

## GREEN (short CLAUDE.md pointer + skill)
8 of 8 loaded the skill unprompted; S1 and S6 fixed; no regressions.
New failure: `--mem` padded without evidence (S1 120G, S3 40G, S8 64G).
Also fixed in code, not prose: `PYTEST_XDIST_AUTO_NUM_WORKERS` joins the
thread variables set to the job's cores (cpu-layout.sh).

## REFACTOR (`--mem` only with evidence)
S1, S3, S8: no `--mem`. S7 (250 GB parquet): still `--mem=300G`. All pass.
