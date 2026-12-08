"""The questions the agent is asked, and how each answer is graded."""
from incidents import answer

_A = answer()

# Each task is a list of questions asked one after another in one conversation.
TASKS = {
    # A large tool result, then a follow-up that needs the same data again.
    "big": [
        "Using the incident export, which service had the most P1 incidents? "
        "Give the service name and its number of P1 incidents.",
        "For that service, what is the id of its most recent P1 incident, "
        "and what root cause is recorded on it?",
    ],
    # A short question about one record: the result is small.
    "small": ["What is the state of incident INC-0042, and which service is it for?"],
}


def grade(task: str, index: int, text: str) -> bool:
    lowered = text.lower()
    if task == "big" and index == 0:
        return _A["service"] in lowered and str(_A["p1_count"]) in lowered
    if task == "big" and index == 1:
        return _A["incident"].lower() in lowered and _A["root_cause"].lower() in lowered
    if task == "small":
        from incidents import incidents
        row = next(r for r in incidents() if r["id"] == "INC-0042")
        return row["state"] in lowered and row["service"] in lowered
    raise KeyError((task, index))
