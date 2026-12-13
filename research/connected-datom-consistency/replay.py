"""Finite model of a two-input barrier with atomic local checkpoints. Python 3.8+."""
from collections import Counter
from itertools import permutations
import json


def check(ok):
    if not ok:
        raise AssertionError("model invariant violated")


def difference(before, after):
    change = Counter(after)
    change.subtract(before)  # Counter subtraction with '-' would discard retractions
    return change


def join(left, right):
    rows = Counter()
    for (opportunity, contact), x in left.items():
        for (key, name), y in right.items():
            if key == contact:
                rows[opportunity, contact, name] += x * y
    return rows


def integrate(view, *parts):
    result = Counter(view)
    for part in parts:
        result.update(part)
    return Counter({k: v for k, v in result.items() if v})


def snapshot(t):
    # A replacement and a new match on the other side in the same batch.
    return (Counter({("o", "a"): 1, ("p", "a"): 1}),
            Counter({("a", "Ada"): 1})) if t == 1 else (
            Counter({("o", "b"): 1, ("p", "a"): 1}),
            Counter({("a", "Ana"): 1, ("b", "Ben"): 1}))


def encode(rows):
    return sorted([*row, weight] for row, weight in rows.items())


def decode(rows):
    return Counter({tuple(row[:-1]): row[-1] for row in rows})


def deliver(state, key, payload):
    inbox = state["inbox"]
    if key in inbox and inbox[key] != payload:
        raise ValueError("identity reused with different content")
    inbox[key] = payload
    while all(side + str(state["t"] + 1) in inbox for side in "LR"):
        t = state["t"] + 1
        left, right, view = map(decode, (state["L"], state["R"], state["view"]))
        new_l, new_r = (decode(inbox[side + str(t)]) for side in "LR")
        dl, dr = difference(left, new_l), difference(right, new_r)
        partial = integrate(view, join(dl, right), join(left, dr))
        updated = integrate(partial, join(dl, dr))
        check(partial != updated)  # negative control for both batches
        expected = Counter((o, c, name) for o, c in new_l for k, name in new_r if k == c)
        check(updated == expected and all(v == 1 for v in updated.values()))
        state.update(t=t, L=encode(new_l), R=encode(new_r), view=encode(updated))
        state["outputs"].append(t)


def visible(job, current, now, expires, complete, permitted):
    # Simplified read gate. No result means unknown, never a negative assertion.
    return job == current and now < expires and complete and permitted


def run():
    batches = {side + str(t): encode(rows) for t in (1, 2)
               for side, rows in zip("LR", snapshot(t))}
    orders = set(permutations([*batches, "L1", "R2"]))
    runs = 0
    for order in sorted(orders):
        for restart in range(len(order) + 1):
            state = dict(inbox={}, t=0, L=[], R=[], view=[], outputs=[])
            for i in range(len(order) + 1):
                if i == restart:
                    state = json.loads(json.dumps(state))
                if i < len(order):
                    key = order[i]
                    deliver(state, key, batches[key])
                    seen = set(order[:i+1])
                    expected = [1, 2] if seen == set(batches) else (
                        [1] if {"L1", "R1"} <= seen else [])
                    check(state["outputs"] == expected)
            runs += 1
    try:
        deliver(state, "L1", [])
    except ValueError:
        pass
    else:
        raise AssertionError("accepted conflicting replay")
    job = ("tenant", 2, 7)  # scope, basis, grant generation
    check(visible(job, job, 9, 10, True, True))
    for other in [("foreign", 2, 7), ("tenant", 3, 7), ("tenant", 2, 8)]:
        check(not visible(job, other, 9, 10, True, True))
    check(not visible(job, job, 10, 10, True, True))
    check(not visible(job, job, 9, 10, False, True))
    check(not visible(job, job, 9, 10, True, False))
    print(f"{len(orders)} orders, {runs} restart cases, replay and visibility checks passed")


if __name__ == "__main__":
    run()
