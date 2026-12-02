"""One-shot scripted scenarios that drive the same control primitives as the
curl demos. These are convenience wrappers around the manual control endpoints;
the scripted resolves call ``SimCloud.resolve_*`` exactly like the HTTP
control routes do.

The script owns every cloud operation it creates (the drill is submitted with
``auto_resolve_ops=False``), so a global ``/control/policy`` of
``create_mode=success`` can neither bind the first volume early nor auto-resolve
the late volume's delete with a failure that would stall capacity recovery.
Ordinary (non-scripted) drills keep following the global policy unchanged.

All waits are driven by the requested delays, not by a fixed horizon: a large
``late_success_delay_seconds`` or a long ``create_timeout_seconds`` is honoured
instead of silently skipping the late-create / delete receipts.
"""

from __future__ import annotations

import asyncio
import time

from .container import Runtime
from .provisioner import submit_drill
from .schemas import DrillCreate, LateSwitchScenarioRequest
from .simcloud import CloudConflict
from .store import DrillNotFound


async def run_late_switch_scenario(
    rt: Runtime, req: LateSwitchScenarioRequest
) -> tuple[dict, dict]:
    zones = rt.settings.zone_names[:2]
    if len(zones) < 2:
        raise ValueError("late-switch scenario requires at least two configured zones")

    # Both submitted zones must be able to host the PVC, otherwise the drill
    # would never perform the requested first-zone timeout -> second-zone bind.
    too_small = [
        name
        for name in zones
        if rt.store.zones[name].capacity_gib < req.size_gib
    ]
    if too_small:
        raise ValueError(
            f"PVC of {req.size_gib} GiB does not fit zone(s) {too_small}; "
            "the late-switch scenario needs both configured zones to fit it"
        )

    payload = DrillCreate(
        name=f"late-scenario-{int(time.time()) % 100000}",
        zones=zones,
        size_gib=req.size_gib,
        create_timeout_seconds=req.create_timeout_seconds,
    )
    drill = await submit_drill(
        rt, payload, auto_resolve_ops=False, preferred_zone=zones[0]
    )
    store = rt.store
    op_a = drill.attempts[0].create_op_id

    script = {
        "drill_id": drill.id,
        "zone_first": zones[0],
        "zone_second": zones[1],
        "create_op_first": op_a,
        "create_op_second": None,
        "late_volume_id": None,
        "delete_op_ids": [],
        "timeline": (
            f"first create in {zones[0]} stays pending until "
            f"{req.late_success_delay_seconds}s (after the "
            f"{req.create_timeout_seconds}s timeout); "
            f"second create in {zones[1]} is resolved created as soon as it "
            "exists; the late first volume is auto-deleted with a "
            f"{req.delete_delay_seconds}s delete result delay; every create/"
            "delete result for this drill is issued only by this script"
        ),
    }

    def resolve_pending(op_id: str | None, outcome: str) -> bool:
        """Resolve an op without ever touching ops of another drill."""
        if not op_id:
            return False
        try:
            if outcome == "created":
                rt.cloud.resolve_create(op_id, "created")
            else:
                rt.cloud.resolve_delete(op_id, "deleted")
            return True
        except (KeyError, CloudConflict):
            return False

    def current_drill():
        try:
            return store.get_drill(drill.id)
        except DrillNotFound:
            return None

    async def resolve_first_late() -> None:
        await asyncio.sleep(req.late_success_delay_seconds)
        if resolve_pending(op_a, "created"):
            script["late_volume_id"] = (
                rt.cloud.create_ops[op_a].volume_id if op_a in rt.cloud.create_ops else None
            )

    async def resolve_second_when_started() -> None:
        while True:
            current = current_drill()
            if current is None:
                return
            if len(current.attempts) >= 2:
                op_b = current.attempts[1].create_op_id
                if op_b and resolve_pending(op_b, "created"):
                    script["create_op_second"] = op_b
                    return
                if op_b:
                    return  # op already resolved by an explicit control call
            await asyncio.sleep(0.05)

    async def resolve_late_deletes_until_cleaned() -> None:
        """Confirm every delete op started for the timed-out first attempt.

        Each retry gets a fresh delete op; the script keeps resolving the
        latest pending one after ``delete_delay_seconds`` until the attempt
        reaches ``cleaned`` (which is when the first zone's capacity returns).
        """
        while True:
            current = current_drill()
            if current is None or not current.attempts:
                return
            first = current.attempts[0]
            if first.state in ("cleaned", "create_failed"):
                return

            pending_id = None
            for dop_id in reversed(first.delete_op_ids):
                dop = rt.cloud.delete_ops.get(dop_id)
                if dop is not None and dop.status == "pending":
                    pending_id = dop_id
                    break
            if pending_id is not None:
                if pending_id not in script["delete_op_ids"]:
                    script["delete_op_ids"].append(pending_id)
                await asyncio.sleep(req.delete_delay_seconds)
                resolve_pending(pending_id, "deleted")
                continue
            await asyncio.sleep(0.05)

    store.spawn(resolve_first_late())
    store.spawn(resolve_second_when_started())
    store.spawn(resolve_late_deletes_until_cleaned())
    return drill.to_dict(), script
