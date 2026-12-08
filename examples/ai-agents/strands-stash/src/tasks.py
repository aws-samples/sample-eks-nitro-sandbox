"""The questions the agent is asked, and how each answer is graded."""
import re

from incidents import SERVICES, STATES, answer, incidents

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
    """An answer is right when it names the correct values, and none of the near misses:
    the count must sit next to the service, and no other P1 incident of that service or
    other state of the record may appear."""
    lowered = text.lower()
    if task == "big" and index == 0:
        service, count = _A["service"], str(_A["p1_count"])
        gap = r"[^\w\n]+"  # punctuation and spaces, never a line break
        word = rf"(?:(?!\d+(?:\W|$))\w+{gap})"  # a word that is not a number
        def pair(name):
            return rf"\b{name}{gap}{word}{{0,6}}?\b{count}\b|\b{count}\b{gap}{word}{{0,3}}{name}\b"
        claimed = (re.findall(rf"\b{service}{gap}{word}{{0,6}}?\b(\d+)\b", lowered)
                   + re.findall(rf"\b(\d+)\b{gap}{word}{{0,3}}{service}\b", lowered))
        rivals = [s for s in SERVICES if s != service and re.search(pair(s), lowered)]
        return re.search(pair(service), lowered) is not None and set(claimed) <= {count} and not rivals
    if task == "big" and index == 1:
        others = [r["id"] for r in incidents() if r["service"] == _A["service"]
                  and r["severity"] == "P1" and r["id"] != _A["incident"]]
        return (_A["incident"].lower() in lowered and _A["root_cause"].lower() in lowered
                and not any(other.lower() in lowered for other in others))
    if task == "small":
        row = next(r for r in incidents() if r["id"] == "INC-0042")
        wrong = [s for s in STATES if s != row["state"]]
        return (row["state"] in lowered and row["service"] in lowered
                and not any(re.search(rf"\b{s}\b", lowered) for s in wrong))
    raise KeyError((task, index))
