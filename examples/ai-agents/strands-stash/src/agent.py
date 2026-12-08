"""Run a Strands agent on Amazon Bedrock, with or without Stash, and print one JSON line.

    python agent.py --arm baseline|stash-mcp|stash-cli --task big|small [...]
    python agent.py --arm stash-mcp --ask "a question" --config ops.toml --mount-name ops

The arms give the agent the same model, system prompt, `shell` and `read` tools and the
same data. They differ only in how the incident server reaches the agent:
  baseline   the server's tools are registered directly; every result enters the context
  stash-mcp  the tools of `stash mcp`; results are saved in the mount, the agent sees a view
  stash-cli  no Stash tools; the agent calls `stash` in its shell
"""
import argparse
import json
import os
import sys
import time
from pathlib import Path

from mcp import StdioServerParameters, stdio_client
from strands import Agent
from strands.models import BedrockModel
from strands.tools.mcp import MCPClient
from strands.vended_tools import read, shell

from tasks import TASKS, grade

MODEL_ID = os.environ.get("BEDROCK_MODEL_ID", "global.anthropic.claude-sonnet-4-5-20250929-v1:0")
SYSTEM_PROMPT = (
    "You are an on-call assistant for an operations team. Use your tools to answer "
    "questions about incidents. Be concise and give exact ids and numbers."
)
HERE = Path(__file__).resolve().parent


def call_count(path: str) -> int:
    try:
        with open(path, encoding="utf-8") as handle:
            return sum(1 for _ in handle)
    except FileNotFoundError:
        return 0


def build_agent(arm: str, config: str, mount_name: str, session_id: str) -> Agent:
    model = BedrockModel(model_id=MODEL_ID, temperature=0.0)
    if arm == "baseline":
        server = StdioServerParameters(
            command=sys.executable, args=[str(HERE / "ticketing_server.py")],
            env={**os.environ, "PYTHONPATH": str(HERE)})
        ticketing = MCPClient(lambda: stdio_client(server))
        return Agent(model=model, system_prompt=SYSTEM_PROMPT, tools=[shell, read, ticketing],
                     callback_handler=None)
    from stash_strands import StrandsStash
    memory = StrandsStash(config_path=config, session_id=session_id, mount_name=mount_name,
                          mcp=(arm == "stash-mcp"))
    return Agent(model=model, system_prompt=SYSTEM_PROMPT, tools=[shell, read],
                 memory_manager=memory, callback_handler=None)


def tool_calls(agent: Agent, start: int) -> list:
    calls = []
    for message in agent.messages[start:]:
        for block in message.get("content", []):
            if "toolUse" in block:
                use = block["toolUse"]
                calls.append({"tool": use["name"], "input": json.dumps(use["input"])[:160]})
    return calls


def context_bytes(agent: Agent) -> dict:
    """What the agent carries into every model call before it has read anything."""
    specs = agent.tool_registry.get_all_tool_specs()
    return {"system_prompt_bytes": len(agent.system_prompt or ""),
            "tool_count": len(specs),
            "tool_schema_bytes": len(json.dumps(specs)),
            "tools": sorted(spec["name"] for spec in specs)}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", required=True, choices=["baseline", "stash-mcp", "stash-cli"])
    parser.add_argument("--task", choices=sorted(TASKS))
    parser.add_argument("--ask", action="append", default=[], help="a question, not graded")
    parser.add_argument("--compact-before", type=int, default=0,
                        help="clear the message history before question N (1 is the first)")
    parser.add_argument("--show-context", action="store_true",
                        help="print the system prompt and tool schemas, and ask nothing")
    parser.add_argument("--config", default="")
    parser.add_argument("--mount-name", default="bench")
    parser.add_argument("--session-id", default="run-1")
    parser.add_argument("--mount-seconds", type=float, default=0.0)
    parser.add_argument("--call-log", default=os.environ.get("TICKETING_CALL_LOG", ""))
    args = parser.parse_args()

    started = time.time()
    agent = build_agent(args.arm, args.config, args.mount_name, args.session_id)
    setup_seconds = time.time() - started
    if args.show_context:
        info = context_bytes(agent)
        print(json.dumps({**info, "system_prompt": agent.system_prompt}))
        agent.cleanup()
        return
    questions = TASKS[args.task] if args.task else args.ask
    answers = []
    try:
        for index, question in enumerate(questions):
            if args.compact_before == index + 1:
                agent.messages.clear()
            before = call_count(args.call_log)
            usage_before = dict(agent.event_loop_metrics.accumulated_usage)
            cycles_before = agent.event_loop_metrics.cycle_count
            first_message = len(agent.messages)
            asked = time.time()
            result = agent(question)
            text = str(result)
            usage = agent.event_loop_metrics.accumulated_usage
            row = {
                "question": question,
                "answer": text,
                "seconds": round(time.time() - asked, 1),
                "turns": agent.event_loop_metrics.cycle_count - cycles_before,
                "input_tokens": usage["inputTokens"] - usage_before["inputTokens"],
                "output_tokens": usage["outputTokens"] - usage_before["outputTokens"],
                "source_calls": call_count(args.call_log) - before,
                "tool_calls": tool_calls(agent, first_message),
            }
            if args.task:
                row["correct"] = grade(args.task, index, text)
            answers.append(row)
    finally:
        agent.cleanup()
    print(json.dumps({"arm": args.arm, "task": args.task, "model": MODEL_ID,
                      "session_id": args.session_id, "setup_seconds": round(setup_seconds, 1),
                      "mount_seconds": args.mount_seconds, "questions": answers}))


if __name__ == "__main__":
    main()
