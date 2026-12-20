"""RAGAS 评测入口 —— **尚未实现**。

为什么这个文件现在什么都不做、还刻意报错退出：

原来的版本只做了一件事——读出 golden_qa.jsonl 的行数，然后打印
`{"cases": N, "status": "dataset-loaded"}`。**它不调用任何模型、不算任何指标**，
但输出长得像一份评测结果。谁跑一次，就会以为自己拿到了分数。

对一个"答错了也没人喊"的系统（见桌面《评估缺口》），这种假分数比没有更危险。
所以这里改成 fail-loud：**要么接入真实的 RAGAS，要么明确失败**，不留中间态。

要接的东西：
  1. golden_qa.jsonl 至少 20～30 道**现场真问过的题**，每题标注答案出自哪份规程的哪一节
     （现在是 1 道 demo-001，样本量没有统计意义）
  2. 对每题调 hdw-qa-api 的 /qa/query，收集 answer + retrieved contexts
  3. 用 RAGAS 算 faithfulness / answer_relevancy / context_precision / context_recall
  4. 结果写到 ../reports/（现在目录是空的）

在那之前，`--force` 只用于确认数据集本身能解析。
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def load_jsonl(path: Path) -> list[dict[str, object]]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def main() -> int:
    ap = argparse.ArgumentParser(description="RAGAS evaluation (NOT IMPLEMENTED)")
    default_ds = Path(__file__).resolve().parent.parent / "datasets" / "golden_qa.jsonl"
    ap.add_argument("dataset", nargs="?", default=str(default_ds))
    ap.add_argument("--force", action="store_true", help="只校验数据集能解析，仍然不算任何指标")
    a = ap.parse_args()

    dataset = Path(a.dataset)
    rows = load_jsonl(dataset)

    print(
        f"数据集可解析：{len(rows)} 道题（{dataset}）",
        file=sys.stderr,
    )
    if not a.force:
        print(
            "\n[未实现] 这个脚本不会计算任何评测指标。\n"
            "  原来的版本会打印一个看起来像分数的 JSON，已经被刻意移除。\n"
            "  接入真实 RAGAS 之前，请不要把任何数字当成准确率。\n"
            "  只校验数据集请加 --force。",
            file=sys.stderr,
        )
        return 2
    print(json.dumps({"cases": len(rows), "status": "dataset-loaded", "evaluated": False}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
