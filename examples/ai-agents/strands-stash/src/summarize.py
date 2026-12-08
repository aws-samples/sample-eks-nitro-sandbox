"""Print the with-versus-without table from the JSON lines that bench.sh wrote.

    python summarize.py /stash/results [task]
"""
import glob
import json
import statistics
import sys

from tasks import grade

ARMS = ["baseline", "stash-mcp", "stash-cli"]


def main() -> None:
    folder = sys.argv[1]
    tasks = sys.argv[2:] or ["big", "small"]
    for task in tasks:
        print(f"task: {task}")
        header = f"{'arm':<10} {'runs':>4} {'correct':>8} {'input tok':>10} {'output tok':>10} " \
                 f"{'turns':>6} {'seconds':>8} {'source calls':>12}"
        for index in range(2 if task == "big" else 1):
            print(f"  question {index + 1}")
            print("  " + header)
            for arm in ARMS:
                rows = []
                for path in glob.glob(f"{folder}/{task}-{arm}.jsonl"):
                    with open(path, encoding="utf-8") as handle:
                        rows += [json.loads(line)["questions"][index] for line in handle if line.strip()]
                for row in rows:
                    row["correct"] = grade(task, index, row["answer"])
                if not rows:
                    continue
                mean = lambda key: statistics.mean(r[key] for r in rows)
                correct = sum(1 for r in rows if r["correct"])
                print(f"  {arm:<10} {len(rows):>4} {correct:>4}/{len(rows):<3} "
                      f"{mean('input_tokens'):>10.0f} {mean('output_tokens'):>10.0f} "
                      f"{mean('turns'):>6.1f} {mean('seconds'):>8.1f} {mean('source_calls'):>12.1f}")


if __name__ == "__main__":
    main()
