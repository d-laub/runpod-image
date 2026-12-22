#!/usr/bin/env bats

ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

@test "Dockerfile copies the slurm skill into the build image" {
    grep -Eq '^COPY skills/slurm /opt/skills/slurm' "$ROOT/Dockerfile"
}

@test "Dockerfile installs the skill for claude, agy and opencode" {
    for d in /root/.claude/skills/slurm /root/.gemini/config/skills/slurm /root/.config/opencode/skills/slurm; do
        grep -Fq "$d" "$ROOT/Dockerfile"
    done
}

@test "skill install runs after setup_bash.sh" {
    setup_line=$(grep -n 'bash /tmp/setup_bash.sh' "$ROOT/Dockerfile" | head -1 | cut -d: -f1)
    skill_line=$(grep -n '/root/.claude/skills/slurm' "$ROOT/Dockerfile" | head -1 | cut -d: -f1)
    [ "$skill_line" -gt "$setup_line" ]
}

@test "SKILL.md frontmatter has name slurm and a Use when description" {
    f="$ROOT/skills/slurm/SKILL.md"
    [ "$(sed -n 1p "$f")" = "---" ]
    sed -n '2,/^---$/p' "$f" | grep -Fxq 'name: slurm'
    sed -n '2,/^---$/p' "$f" | grep -Eq '^description: Use when'
}
