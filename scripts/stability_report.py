"""Compare QingType test evidence. No access to live settings or input sessions."""
import json
import math
from pathlib import Path
import re

import input_quality

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "tests/fixtures/stability-baseline.json"
ISSUES = ROOT / "docs/stability-issues.json"

# These are independent suite summaries, not a sum of all printed PASS lines.
SUITES = {
    "候选窗": "candidate placement and interaction checks",
    "离线引擎": "offline factory engine checks",
    "雾凇": "Rime Ice engine integration checks",
    "雾凇加万象": "Rime Ice engine integration checks",
    "模糊音": "fuzzy pinyin real-engine checks",
    "设置安全": "settings safety checks",
    "个人词库和配置事务": "personal dictionary, import/export and deployment-transaction checks",
    "导入与迁移": "content and migration checks",
    "安装与恢复": "factory setup, optional catalog, installation rollback and native cache checks",
    "学习与恢复": "learning behavior, persistence, portable backup and recovery checks",
}
GROUPS = {"sentence": "中文长句", "typo": "纠错", "common": "日常词", "term": "术语", "mixed": "混输"}
LATENCY = {"typing": "普通逐键", "longTyping": "长句逐键", "backspace": "退格", "sessionRestart": "重建会话"}
MANUAL = ["真实应用切换焦点及选区保护", "实体键盘与触控板选词、滚动和跨页",
          "多屏、缩放及全屏定位", "休眠唤醒与长时间连续使用"]


def load_issues(path=ISSUES):
    rows = json.loads(path.read_text(encoding="utf-8"))
    result, claimed = {}, set()
    for item in rows:
        key = item["id"]
        checks = item["checks"]
        if (not re.fullmatch(r"QT-[0-9]{3,}", key) or key in result
                or item["priority"] not in ("P0", "P1", "P2", "P3")
                or not all(item[f].strip() for f in ("title", "observed", "steps"))
                or not isinstance(checks, list) or not all(isinstance(s, str) and s.strip() for s in checks)
                or len(set(checks)) != len(checks) or claimed.intersection(checks)
                or (item["fixedIn"] is not None and (not checks or not item["fixedIn"].strip()))
                or (checks and not (ROOT / item["test"]).is_file())):
            raise ValueError(f"缺陷档案不完整或编号、用例重复 {key}")
        result[key] = item
        claimed.update(checks)
    return result


def count_suites(suite, model):
    counts = {}
    for name, label in SUITES.items():
        text = model if name == "雾凇加万象" else suite
        matches = re.findall(r"^PASS: ([0-9]+) " + re.escape(label) + r"\b", text, re.M)
        if len(matches) == 1 and int(matches[0]) > 0:
            counts[name] = int(matches[0])
    return counts


def benchmark(raw, fixture, machine):
    """Only accept real, completed, isolated runs. Store ranks, never input strings."""
    ranks = input_quality.ranks(raw)
    samples = raw["memorySamples"]
    if (raw["format"] != "org.qingtype.engine-stress" or raw["formatVersion"] != 2
            or raw["workloadVersion"] != 3 or raw["profile"] != "ice-model" or raw["schema"] != "rime_ice"
            or raw["optionalModelLoaded"] is not True or raw["separateDeploy"] is not True
            or raw["hostKeyboardEvents"] is not False or raw["realApplicationInputVerified"] is not False
            or raw["dataIsolated"] is not True or raw["memorySamplesTruncated"] is not False
            or raw["minimumSeconds"] != 30 or raw["requestedCycles"] != 100
            or not 30 <= raw["elapsedSeconds"] < math.inf or len(samples) < 2
            or not 0 < raw["maximumWallGapSeconds"] <= 3 or samples[-1]["elapsedSeconds"] < 30
            or samples[0]["residentKB"] != raw["warmResidentKB"]
            or samples[-1]["residentKB"] != raw["finalResidentKB"]):
        raise ValueError("压力测试参数、计数或采样完整性不合格")
    summary = {
        "fixtureSHA256": fixture, "modelSHA256": raw["modelSHA256"],
        "corpusSHA256": raw["quality"]["corpusSHA256"], "machine": machine,
        "ranks": {g: "".join(map(str, items)) for g, items in ranks.items()},
        "p95MS": {op: raw["offscreenLatency"][op]["p95MS"] for op in LATENCY},
        "rssDeltaKB": raw["finalResidentKB"] - raw["warmResidentKB"],
        "peakFootprintKB": samples[-1]["processPeakFootprintKB"],
        **{k: raw[k] for k in ("workloadVersion", "minimumSeconds", "cycles", "verifiedCommits",
                              "cancelledCompositions", "editedCompositions")},
    }
    validate_benchmark(summary)
    return summary


def validate_benchmark(b):
    if (not all(re.fullmatch("[a-f0-9]{64}", b[k]) for k in ("fixtureSHA256", "modelSHA256", "corpusSHA256"))
            or set(b["ranks"]) != set(GROUPS) or not all(re.fullmatch("[0-5]{1000}", r) for r in b["ranks"].values())
            or not b["machine"] or b["workloadVersion"] != 3 or b["minimumSeconds"] != 30
            or not all(type(b[k]) is int and b[k] > 0 for k in
                       ("cycles", "verifiedCommits", "cancelledCompositions", "editedCompositions"))
            or b["cycles"] < 100 or b["verifiedCommits"] + b["cancelledCompositions"] != b["cycles"]
            or b["editedCompositions"] > b["cycles"]
            or set(b["p95MS"]) != set(LATENCY) or not all(0 < n < math.inf for n in b["p95MS"].values())
            or not math.isfinite(b["rssDeltaKB"]) or not 0 < b["peakFootprintKB"] < math.inf):
        raise ValueError("压力测试或逐题名次无效")


def validate_snapshot(data):
    validate_benchmark(data["benchmark"])
    if (data["format"] != "qingtype-stability-v1"
            or not re.fullmatch("[a-f0-9]{40}", data["sourceCommit"])
            or type(data["workingTreeClean"]) is not bool
            or set(data["suites"]) != set(SUITES)
            or not all(type(n) is int and n > 0 for n in data["suites"].values())
            or not data["issues"] or not all(re.fullmatch(r"QT-[0-9]{3,}", key) and state in ("open", "fixed")
                                           for key, state in data["issues"].items())):
        raise ValueError("基线或本轮快照缺项、格式不匹配或数据无效")


def compare_issues(issues, old, logs):
    passed = set(re.findall(r"^PASS: (.+)$", logs, re.M))
    failed = set(re.findall(r"^FAIL: (.+)$", logs, re.M))
    # Uncaught Swift test errors can include the assertion inside SettingsError.invalid.
    failed.update(re.findall(r'\.invalid\("FAIL: ([^"\n]+)"\)', logs))
    changes = {"新增记录": [], "复发": [], "新修复": [], "仍未解决": [], "关联测试失败": [], "未验证": []}
    for key, row in issues.items():
        checks = set(row["checks"])
        fixed = row["fixedIn"] is not None
        if key not in old:
            changes["新增记录"].append(key)
        if checks & failed:
            changes["关联测试失败"].append(key)
        elif not checks or not checks <= passed:
            changes["未验证"].append(key)
        elif fixed and old.get(key) == "open":
            changes["新修复"].append(key)
        if not fixed:
            changes["仍未解决"].append(key)
            if old.get(key) == "fixed":
                changes["复发"].append(key)
    return changes


def compare(current, ref, issues, logs, result):
    failures, gaps, warnings = result["failures"], result["incomplete"], result["review"]
    changes = compare_issues(issues, ref["issues"], logs)
    result["issues"] = changes
    missing = sorted(set(ref["issues"]) - set(issues))
    if missing:
        gaps.append("缺陷档案缺少历史编号 " + "、".join(missing))
    if changes["关联测试失败"] or changes["复发"]:
        failures.append("历史问题已重新打开或关联测试失败，请核对编号和复现步骤")
    if any(issues[key]["fixedIn"] for key in changes["未验证"]):
        gaps.append("有已修复问题缺少本轮回归证据")
    if changes["仍未解决"]:
        warnings.append("缺陷档案中仍有未解决的问题")
    for name in SUITES:
        n = current["suites"].get(name)
        if n is None:
            gaps.append(name + "缺少唯一的通过汇总")
        elif n < ref["suites"][name]:
            warnings.append(name + "的检查数减少，请核对覆盖范围")
    new, old = current["benchmark"], ref["benchmark"]
    if new is None:
        gaps.append("缺少有效的雾凇加万象压力测试或 v2 成绩")
        return
    different = [k for k in ("fixtureSHA256", "modelSHA256", "corpusSHA256") if new[k] != old[k]]
    if different:
        gaps.append("测试材料变化，停止跨版本比较 " + "、".join(different))
        return
    scores = {}
    for group, label in GROUPS.items():
        a, b = old["ranks"][group], new["ranks"][group]
        before, now = a.count("1"), b.count("1")
        scores[group] = dict(before=before, top1=now, before5=1000-a.count("0"), top5=1000-b.count("0"),
                             lost=[i for i, (x, y) in enumerate(zip(a, b), 1) if x == "1" and y != "1"],
                             gained=[i for i, (x, y) in enumerate(zip(a, b), 1) if x != "1" and y == "1"])
        if now < before or b.count("0") > a.count("0"):
            warnings.append(label + "的首选或前五命中数下降")
        elif scores[group]["lost"]:
            warnings.append(label + "有原首选丢失，详见分组题号")
    result["quality"] = scores
    if new["machine"] != old["machine"]:
        gaps.append("硬件型号或系统版本不同，跳过性能差值")
        return
    result["performanceComparable"] = True
    for op, label in LATENCY.items():
        base = old["p95MS"][op]
        if new["p95MS"][op] - base > max(0.5, 0.2 * base):
            warnings.append(label + " P95 上升，请在同机空闲时复测")
    if new["rssDeltaKB"] >= 64 * 1024 or new["peakFootprintKB"] - old["peakFootprintKB"] > 32 * 1024:
        warnings.append("短测内存增长或峰值偏高，请单独复测")


def markdown(result, ref, current, issues):
    def version(row):
        return row["sourceCommit"][:7] + ("" if row["workingTreeClean"] else "（含本地修改）")
    text = ["# 清言稳定性检查", "", f'**{result["status"]}**　{result["date"]}',
            "", f'本轮 `{version(current)}`，对照 `{version(ref)}`。仅覆盖本机自动化与隔离输入。', ""]
    for k, title in (("failures", "失败"), ("incomplete", "证据不足"), ("review", "需复核")):
        text += [f"- **{title}**　{msg}" for msg in result[k]]
    text += ["", "## 缺陷档案", "", "按根因编号。新增记录可能是旧问题，关联用例失败需复现后再认定复发。", ""]
    for label, keys in result["issues"].items():
        text.append(f"- {label} {len(keys)}　" + "、".join(keys))
    text += ["", "| 编号 | 级别 | 根因或现象 | 回归证据 |", "|---|---|---|---|"]
    for key, row in issues.items():
        status = next((s for s in ("关联测试失败", "未验证") if key in result["issues"][s]), "通过")
        text.append(f'| {key} | {row["priority"]} | {row["title"]} | {status} |')
    text += ["", "## 自动化检查", "", "| 检查组 | 基线 | 本轮通过 |", "|---|---:|---:|"]
    for name in SUITES:
        text.append(f'| {name} | {ref["suites"][name]} | {current["suites"].get(name, "未验证")} |')
    if result.get("quality"):
        text += ["", "## v2 整条上屏", "", "每组 1,000 条合成题，关闭学习。增减按组内原始顺序逐题对照。",
                 "", "| 类别 | 基线首选 | 本轮首选 | 变化（百分点） | 新增 / 丢失 | 前五（基线 → 本轮） |",
                 "|---|---:|---:|---:|---:|---:|"]
        for group, label in GROUPS.items():
            s = result["quality"][group]
            text.append(f'| {label} | {s["before"]/10:.1f}% | {s["top1"]/10:.1f}% | '
                        f'{(s["top1"]-s["before"])/10:+.1f} | {len(s["gained"])} / {len(s["lost"])} | '
                        f'{s["before5"]} → {s["top5"]} |')
        text += ["", "具体题号见同目录 report.json 中的 quality，组内从 1 开始计数。"]
    b = current["benchmark"]
    if b:
        old = ref["benchmark"] if result.get("performanceComparable") else None
        text += ["", "## 隔离压力与性能", "",
                 f'预热后计时至少 30 秒，共 {b["cycles"]} 轮，核对上屏 {b["verifiedCommits"]} 次、'
                 f'取消 {b["cancelledCompositions"]} 次，其中 {b["editedCompositions"]} 轮包含编辑。',
                 "", "| 指标 | 基线 | 本轮 |", "|---|---:|---:|"]
        for op, name in LATENCY.items():
            base = f'{old["p95MS"][op]:.3f}' if old else "不可比"
            text.append(f'| {name} P95（ms） | {base} | {b["p95MS"][op]:.3f} |')
        for key, name in (("rssDeltaKB", "预热后 RSS 增量"), ("peakFootprintKB", "进程物理占用峰值")):
            base = f'{old[key]/1024:.2f}' if old else "不可比"
            text.append(f'| {name}（MiB） | {base} | {b[key]/1024:.2f} |')
        text += ["", "仅计引擎和离屏布局。单次短测不能判断长期泄漏或实际屏幕延迟。"]
    text += ["", "## 待实机验收", ""] + ["- [ ] " + m for m in MANUAL]
    text += ["", "按仓库 docs/COMPATIBILITY.md 按应用记录。原始日志只留在本机本次报告目录。"]
    return "\n".join(line.rstrip() for line in text) + "\n"
