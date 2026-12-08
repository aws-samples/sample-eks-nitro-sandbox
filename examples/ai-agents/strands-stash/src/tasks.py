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


_GAP = r"[^\w\n]+"  # punctuation and spaces, never a line break
_WORD = rf"(?:(?!\d+(?:\W|$))\w+{_GAP})"  # a word that is not a number
# A claim that a service had a number of P1 incidents, in the two shapes the answers use:
# "<service> ... <n>" with at most six words between (a list line "ledger: 7", or "ledger had
# the most with 7"), and "<n> P1 incidents for <service>" (or "<n> was the count for").
_REVERSE = rf"(?:p1{_GAP})?(?:incidents?{_GAP})?(?:(?:was|is){_GAP}the{_GAP}count{_GAP})?(?:for|in|on){_GAP}"


def count_claims(lowered: str) -> set:
    found = set()
    for name in SERVICES:
        for n in re.findall(rf"\b{name}\b{_GAP}{_WORD}{{0,6}}?\b(\d+)\b", lowered):
            found.add((name, n))
        for n in re.findall(rf"\b(\d+){_GAP}{_REVERSE}{name}\b", lowered):
            found.add((name, n))
    return found


def grade(task: str, index: int, text: str) -> bool:
    """An answer is right when it names the correct values, and none of the near misses:
    the count must sit next to the service, and no other P1 incident of that service or
    other state of the record may appear."""
    lowered = text.lower()
    if task == "big" and index == 0:
        service, count = _A["service"], str(_A["p1_count"])
        claims = count_claims(lowered)
        return (service, count) in claims and all(c == count for s, c in claims if s == service) \
            and not any(c == count for s, c in claims if s != service)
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
