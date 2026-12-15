"""A Strands agent whose only tool is the box's shell. Run it with box-agent.toml.

The model call goes through the box's gateway, which signs it with the pod's role. The agent
process holds no AWS credentials. Every command it runs is decided by the box's policy.
"""
import os
import subprocess
import sys

from strands import Agent, tool
from strands.models import BedrockModel


@tool
def shell(command: str) -> str:
    """Run one shell command and return its output, or the box's refusal."""
    done = subprocess.run(["bash", "-c", command], capture_output=True, text=True, timeout=60)
    return (done.stdout + done.stderr).strip()[:6000] or "(no output)"


agent = Agent(
    model=BedrockModel(model_id=os.environ["BEDROCK_MODEL_ID"], temperature=0.0),
    system_prompt=(
        "You are an on-call assistant. The Stash mount is at /stash/ops: read files there with cat, "
        "and search with `stash search ops \"<words>\" --path '/plugin/runbooks/*'`. "
        "If a command is refused, quote the refusal and stop."
    ),
    tools=[shell],
    callback_handler=None,
)
print(agent(sys.argv[1]))
