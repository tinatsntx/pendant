from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def test_owner_preflight_stops_without_sync_evidence_or_exact_firmware():
    plan = (ROOT / "docs/m4-gated-ack-plan.md").read_text(encoding="utf-8")
    owner_script = plan.split("## Owner script", maxsplit=1)[1]
    preflight = next(line for line in owner_script.splitlines() if line.startswith("1. "))
    assert "STOP unless dated evidence shows the official sync completed with zero pending recordings" in preflight
    assert "STOP if the firmware version is unknown or differs from the exact version" in preflight


def test_ci_runs_flag_enabled_ack_suite_in_its_own_step():
    workflow = (ROOT / ".github/workflows/pendant-core.yml").read_text(encoding="utf-8")
    flagged = "run: swift test -Xswiftc -DPENDANT_SYNTHETIC_ACK --filter AckTrialTests"
    steps = workflow.split("\n      - ")
    assert sum(flagged in step for step in steps) == 1
    assert any(step.rstrip().endswith("run: swift test") for step in steps)
    assert any(step.rstrip().endswith("run: bash Scripts/check-api.sh") for step in steps)
    assert workflow.count("PENDANT_SYNTHETIC_ACK") == 1
