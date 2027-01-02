"""Build, run and compare isolated QingType checks; never install or change input sources."""
import argparse
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

from acceptance_build import file_digest
from bundle_identity import check_bundle_identity
import input_quality
from stability_report import (BASELINE, ROOT, benchmark, compare, count_suites, load_issues,
                              markdown, validate_snapshot)

APP = ROOT / "build/QingType.app"
ENGINE = APP / "Contents/MacOS/QingType"
ICE = "QINGTYPE_RIME_ICE_TEST_PACKAGE"
MODEL = "QINGTYPE_RIME_ICE_TEST_MODEL"
MODEL_SHA = MODEL + "_SHA256"
REQUIRE = "QINGTYPE_REQUIRE_RIME_ICE_TEST"


def machine():
    hw = subprocess.check_output(["sysctl", "-n", "hw.model"], text=True).strip()
    return f"{hw} {platform.machine()} macOS {platform.mac_ver()[0]}"


def fixture_digest(package):
    # Hash Rime resources, independent of git metadata, working directory and timestamps.
    digest = hashlib.sha256()
    roots = [p for p in package.iterdir() if p.name in ("cn_dicts", "en_dicts", "lua", "opencc", "LICENSE")
             or p.suffix == ".yaml"]
    for root in sorted(roots):
        if root.is_symlink():
            raise ValueError("雾凇测试资源含有链接")
        for path in sorted(root.rglob("*")) if root.is_dir() else [root]:
            if path.is_symlink():
                raise ValueError("雾凇测试资源含有链接")
            if path.is_file() and path.name != ".DS_Store":
                digest.update(path.relative_to(package).as_posix().encode() + b"\0")
                digest.update(bytes.fromhex(file_digest(path)))
    return digest.hexdigest()


def fixtures(env, reference, gaps):
    package = Path(env.get(ICE) or ROOT / "build/rime-ice-fixture").expanduser().absolute()
    if not (package / "rime_ice.schema.yaml").is_file():
        gaps.append("未提供完整雾凇测试包，请设置 " + ICE)
        return None, None
    sha = env.get(MODEL_SHA) or reference["benchmark"]["modelSHA256"]
    if not re.fullmatch("[0-9a-f]{64}", sha):
        raise ValueError("预期的万象摘要格式无效")
    # Only the exact pinned file is eligible for local discovery. No settings, database or input log.
    model = Path(env.get(MODEL) or Path.home() / "Library/QingType" / f"qingtype_model_{sha}.gram")
    model = model.expanduser().absolute()
    if not model.is_file():
        gaps.append("缺少本地万象测试模型，请设置 " + MODEL)
        return package, None
    if model.is_symlink() or file_digest(model) != sha:
        gaps.append("万象测试模型为链接或校验失败，不加载该文件")
        return package, None
    return package, (model, sha)


def run_stage(directory, name, args, env, result):
    print(f"运行 {name} …", flush=True)
    out, err = directory / (name + ".log"), directory / (name + ".err")
    try:
        with out.open("w") as stdout, err.open("w") as stderr:
            proc = subprocess.run(args, cwd=ROOT, stdout=stdout, stderr=stderr, env=env, timeout=1800)
        code = proc.returncode
    except (OSError, subprocess.TimeoutExpired) as exc:
        result["failures"].append(f"{name} 无法运行或超时（{type(exc).__name__}）")
        code = -1
    result["stages"][name] = code
    logs = out.read_text(errors="replace") + "\n" + err.read_text(errors="replace")
    if code or re.search(r"^(?:FAIL:|FAILED \(|ERROR:)", logs, re.M):
        result["failures"].append(f"{name} 失败，查看 {name}.log 和 {name}.err")
        return logs, False
    if re.search(r"^(?:SKIP:|OK \(.*skipped=[1-9])", logs, re.M):
        result["incomplete"].append(name + " 有跳过项")
    return logs, True


def collect(directory, ref, current, result, evidence):
    env = dict(os.environ)
    package, model = fixtures(env, ref, result["incomplete"])
    # The suite must exercise the no-model variant even when the caller exports a model.
    for key in (ICE, MODEL, MODEL_SHA, REQUIRE):
        env.pop(key, None)
    if package:
        fingerprint = fixture_digest(package)
        env.update({ICE: str(package), REQUIRE: "1"})
    _, built = run_stage(directory, "build", ["./scripts/build-dev.sh"], env, result)
    if not built:
        return
    info = check_bundle_identity([APP, APP / "Contents/Applications/QingType Settings.app"],
                                 expected_commit=current["sourceCommit"])
    current["workingTreeClean"] = info["workingTreeClean"]
    binary = file_digest(ENGINE)
    suite, ok = run_stage(directory, "suite", ["./scripts/test.sh"], env, result)
    evidence["suite"] = suite
    if ok and "PASS: input source identity, settings bundle, and update isolation" not in suite.splitlines():
        result["incomplete"].append("完整测试缺少结束标记")
    if package and model:
        path, sha = model
        print("使用已校验的本地万象副本，隔离测试，不修改输入法设置。", flush=True)
        env.update({MODEL: str(path), MODEL_SHA: sha})
        evidence["model"], _ = run_stage(directory, "wanxiang", [ENGINE, "--rime-ice-engine-test", package], env, result)
        _, ok = run_stage(directory, "benchmark", [
            ENGINE, "--engine-stress-test", "100", "--minimum-seconds", "30", "--separate-deploy",
            "--profile", "ice-model", "--quality-corpus", input_quality.CORPUS], env, result)
        if ok:
            raw = input_quality.read_report(directory / "benchmark.log")
            if raw.get("modelSHA256") != sha or fixture_digest(package) != fingerprint:
                raise ValueError("测试材料前后不一致")
            current["benchmark"] = benchmark(raw, fingerprint, machine())
    if binary != file_digest(ENGINE):
        evidence.clear()
        raise ValueError("测试期间构建发生变化")


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def status(result):
    if result["failures"]:
        return "失败", 1
    if result["incomplete"]:
        return "检查不完整", 2
    if result["review"]:
        return "需复核", 3
    return "自动化通过", 0


def check(directory, ref, issues):
    result = dict(date=datetime.now().astimezone().isoformat(timespec="seconds"),
                  stages={}, failures=[], incomplete=[], review=[])
    current = dict(format="qingtype-stability-v1", sourceCommit=subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        workingTreeClean=False, suites={}, benchmark=None,
        issues={key: "fixed" if item["fixedIn"] else "open" for key, item in issues.items()})
    evidence = {}
    try:
        collect(directory, ref, current, result, evidence)
    except (ValueError, OSError, KeyError, IndexError, TypeError, AttributeError, subprocess.SubprocessError) as exc:
        result["failures"].append(f"结果校验失败（{type(exc).__name__}） {exc}")
        current["benchmark"] = None
    except KeyboardInterrupt:
        result["incomplete"].append("检查被中断，保留已完成阶段的结果")
        current["benchmark"] = None
    current["suites"] = count_suites(evidence.get("suite", ""), evidence.get("model", ""))
    compare(current, ref, issues, "\n".join(evidence.values()), result)
    result["status"], code = status(result)
    result.update(current=current, baseline=ref["sourceCommit"])
    write_json(directory / "report.json", result)
    (directory / "report.md").write_text(markdown(result, ref, current, issues), encoding="utf-8")
    if not result["failures"] and not result["incomplete"]:
        write_json(directory / "snapshot.json", current)
    print(result["status"], directory / "report.md")
    for reason in result["failures"] + result["incomplete"] + result["review"]:
        print("-", reason)
    return code


def main():
    parser = argparse.ArgumentParser(description="清言本机稳定性回归与版本对比。不会安装、推送或开启后台监控。")
    parser.add_argument("--baseline", default=BASELINE, type=Path, help="指定已复核的 snapshot.json")
    args = parser.parse_args()
    try:
        ref = json.loads(args.baseline.read_text(encoding="utf-8"))
        validate_snapshot(ref)
        issues = load_issues()
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
        parser.error(f"检查基线或缺陷档案无效 {exc}")
    root = ROOT / "build/stability"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (root / ".lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error("已有稳定性检查在运行")
        directory = Path(tempfile.mkdtemp(prefix=datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=root))
        print("本次检查目录", directory, flush=True)
        return check(directory, ref, issues)


if __name__ == "__main__":
    raise SystemExit(main())
