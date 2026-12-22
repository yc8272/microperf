#!/usr/bin/env python3
"""Set up one parity trial on the original MicroPerf side.

Step "agent" (before the agent runs) creates, under <trial_dir>:

    agent/instances/<system>/<variant>/       copy the agent edits        (L_O)
                                              (mounted in the agent container as
                                              /workspace/system, as in Harbor)
    prompt.txt                                upstream agents/prompt.txt, rendered
                                              with {work_dir} = /workspace/system
    trial.env                                 SYSTEM / VARIANT / WORK_DIR for run_parity.sh

Step "baselines" (after the agent finishes, so the reference is not sitting next
to the agent's workspace while it works) adds:

    degraded/instances/<system>/<variant>/    pristine injected instance (L_D)
    reference/strong-base/<system>/<base>/    strong-base reference      (L_R)

Each of degraded/, reference/ and agent/ is laid out like upstream repo/, so
scripts/benchmark.sh can measure it unchanged.

Usage: prepare.py agent|baselines <microperf_root> <task> <trial_dir>
  task: a Harbor task id (microperf-hotel-c2), its short form (hotel-c2) or an
        upstream variant directory name (hotelreservation-c2).
"""

from __future__ import annotations

import shutil
import sys
from pathlib import Path

# system dir -> (BASE_NAME in scripts/benchmark.sh, short name used in Harbor task ids)
SYSTEMS = {
    "hotel": ("hotelreservation", "hotel"),
    "martian-bank-demo": ("martian-bank-demo", "martian"),
}

# martian-bank-demo's .gitignore excludes "*.env", so these files were never
# committed and the stack cannot start without them. Same files and values as
# the Harbor adapter (src/microperf/src/microperf/adapter.py, MISSING_ENV_FILES).
_DB_URL = 'DB_URL="mongodb://root:example@mongo:27017/?authSource=admin"\n'
MISSING_ENV_FILES = {
    "martian-bank-demo": {
        "ui/.env": (
            "VITE_ACCOUNTS_URL=http://dashboard:5000/account\n"
            "VITE_USERS_URL=http://customer-auth:8000/api/users\n"
            "VITE_ATM_URL=http://atm-locator:8001/api/atm\n"
            "VITE_TRANSFER_URL=http://dashboard:5000/transaction\n"
            "VITE_LOAN_URL=http://dashboard:5000/loan\n"
        ),
        "customer-auth/.env": _DB_URL + 'JWT_SECRET="dev-jwt-secret"\n',
        "atm-locator/.env": _DB_URL,
        "accounts/.env": _DB_URL,
        "loan/.env": _DB_URL,
        "transactions/.env": _DB_URL,
        "dashboard/.env": _DB_URL,
        "transaction-sender-resolver/.env": _DB_URL,
        "transaction-receiver-resolver/.env": _DB_URL,
        "transaction-executor/.env": _DB_URL,
        "performance_locust/target_profiles.env": (
            "DIRECT_VITE_USERS_URL=http://customer-auth:8000/api/users\n"
            "DIRECT_VITE_ATM_URL=http://atm-locator:8001/api/atm\n"
            "DIRECT_VITE_ACCOUNTS_URL=http://dashboard:5000/account\n"
            "DIRECT_VITE_TRANSFER_URL=http://dashboard:5000/transaction\n"
            "DIRECT_VITE_LOAN_URL=http://dashboard:5000/loan\n"
            "GATEWAY_VITE_USERS_URL=http://nginx:8080/api/users\n"
            "GATEWAY_VITE_ATM_URL=http://nginx:8080/api/atm\n"
            "GATEWAY_VITE_ACCOUNTS_URL=http://nginx:8080/api/account\n"
            "GATEWAY_VITE_TRANSFER_URL=http://nginx:8080/api/transaction\n"
            "GATEWAY_VITE_LOAN_URL=http://nginx:8080/api/loan\n"
        ),
    },
}

# Where the agent container mounts the workspace: the same path as the Harbor task,
# and free of the variant name (which names the injected anti-pattern).
PROMPT_WORK_DIR = "/workspace/system"

# Same files clean_instance.sh drops; the Harbor adapter skips them too.
IGNORE = shutil.ignore_patterns(".git", ".measurement_counter", "CLAUDE.md", "measure.py", "results")


def resolve(repo: Path, task: str) -> tuple[str, str]:
    name = task.removeprefix("microperf-")
    for system, (base, short) in SYSTEMS.items():
        instances = repo / "instances" / system
        if name.startswith(short + "-"):
            variant = f"{base}-{name[len(short) + 1:]}"
        elif name.startswith(base + "-"):
            variant = name
        else:
            continue
        if (instances / variant).is_dir():
            return system, variant
    raise SystemExit(f"unknown task {task!r} (supported systems: {', '.join(SYSTEMS)})")


def copy(src: Path, dst: Path, system: str) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src, dst, symlinks=True, ignore=IGNORE)
    for rel, content in MISSING_ENV_FILES.get(system, {}).items():
        path = dst / rel
        if path.parent.is_dir() and not path.exists():
            path.write_text(content)


def restore_tracing_header(tree: Path, reference: Path) -> None:
    """Restore the upstream attribution without changing the injected Go code."""
    rel = Path("hotelReservation/tracing/mux.go")
    target = tree / rel
    header, body = target.read_bytes().split(b"\n", 1)
    if header == b"// Copyright (c) microperf-benchmark contributors.":
        original = (reference / rel).read_bytes().split(b"\n", 1)[0]
        target.write_bytes(original + b"\n" + body)


def render_prompt(template: str, work_dir: str) -> str:
    # The Harbor instruction.md is this same text without the two section labels.
    lines = [l for l in template.splitlines() if l.strip() not in ("system prompt:", "user instruction:")]
    return "\n".join(lines).replace("{work_dir}", work_dir).strip() + "\n"


def main() -> int:
    if len(sys.argv) != 5 or sys.argv[1] not in ("agent", "baselines"):
        print(__doc__, file=sys.stderr)
        return 2
    step, root, task, trial = sys.argv[1], Path(sys.argv[2]).resolve(), sys.argv[3], Path(sys.argv[4]).resolve()
    repo = root / "repo"
    system, variant = resolve(repo, task)
    base = SYSTEMS[system][0]
    instance = repo / "instances" / system / variant
    ref = repo / "strong-base" / system / base

    if step == "agent":
        if trial.exists():
            raise SystemExit(f"{trial} already exists")
        work_dir = trial / "agent" / "instances" / system / variant
        copy(instance, work_dir, system)
        if system == "hotel":
            restore_tracing_header(work_dir, ref)
        (trial / "prompt.txt").write_text(render_prompt((root / "agents" / "prompt.txt").read_text(), PROMPT_WORK_DIR))
        (trial / "trial.env").write_text(f"SYSTEM={system}\nVARIANT={variant}\nWORK_DIR={work_dir}\n")
        print(f"{task}: {system}/{variant} -> {work_dir}")
    else:
        degraded = trial / "degraded" / "instances" / system / variant
        copy(instance, degraded, system)
        if system == "hotel":
            restore_tracing_header(degraded, ref)
        copy(ref, trial / "reference" / "strong-base" / system / base, system)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
