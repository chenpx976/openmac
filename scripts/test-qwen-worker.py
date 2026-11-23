#!/usr/bin/env python3
"""用本地真实录音检查已安装 Qwen 的分段、采样完整性和进程复用，不写消息队列。"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.parse import unquote, urlparse
import wave


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("audio", nargs="+", type=Path, help="顺序拼接的本地录音，总时长不超过 30 分钟")
    args = parser.parse_args()
    app = Path.home() / "Applications/OpenMac Live.app/Contents"
    binary = app / "MacOS/openmac"
    helper = app / "Helpers/openmac-qwen-worker"
    model = Path.home() / "Library/Application Support/OpenMacLive/models/Qwen3-ASR-1.7B-4bit/model.safetensors"
    if not binary.is_file() or not os.access(helper, os.X_OK) or not model.is_file():
        parser.error("请先安装 Qwen 模型和 OpenMac Live 应用")
    if not shutil.which("ffmpeg"):
        parser.error("此集成检查需要 ffmpeg 解码录音")
    for audio in args.audio:
        if not audio.is_file():
            parser.error(f"录音不存在：{audio}")

    output = Path(tempfile.mkdtemp(prefix="openmac-qwen-check-"))
    print(f"检查记录：{output}", flush=True)
    source = output / "source.wav"
    frames = bytearray()
    for audio in args.audio:
        frames.extend(subprocess.check_output([
            "ffmpeg", "-v", "error", "-i", str(audio.resolve()),
            "-ar", "16000", "-ac", "1", "-f", "s16le", "pipe:1",
        ], timeout=120))
        if len(frames) > 1800 * 32000:
            parser.error("拼接录音超过 30 分钟")
    if not frames:
        parser.error("录音没有采样")
    with wave.open(str(source), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(frames)

    config = Path.home() / "Library/Application Support/OpenMacLive/config.json"
    prompt = json.loads(config.read_text()).get("speechPrompt", "") if config.exists() else ""
    session = output / "session"
    session.mkdir(mode=0o700)
    helper_pids = set()
    with (output / "worker.log").open("w") as log:
        process = subprocess.Popen([str(binary), "--speech-worker", str(session)], stdout=log, stderr=log)

        def request(file, operation, offset=0):
            started = time.monotonic()
            pending = session / "pending.json"
            pending.write_text(json.dumps(dict(file=file.as_uri(), prompt=prompt,
                                              operation=operation, startOffset=offset)))
            pending.replace(session / "input.json")
            response = session / "output.json"
            while not response.exists():
                if process.poll() is not None:
                    raise RuntimeError(f"工作进程退出：{process.returncode}")
                if time.monotonic() - started > 600:
                    raise TimeoutError("工作进程请求超过 600 秒")
                time.sleep(.05)
            result = json.loads(response.read_text())
            response.unlink()
            if result.get("error"):
                raise RuntimeError(result["error"])
            return result, round(time.monotonic() - started, 2)

        try:
            plan, _ = request(source, "prepare")
            parts = plan["plan"]["parts"]
            files = [Path(unquote(urlparse(part["file"]).path)) for part in parts]
            rebuilt = bytearray()
            for part, file in zip(parts, files):
                if abs(part["start"] - len(rebuilt) / 32000) > 1 / 16000:
                    raise AssertionError("分段时间存在间隙或重叠")
                if part["duration"] > 300.001:
                    raise AssertionError("单段超过 5 分钟")
                rebuilt.extend(subprocess.check_output([
                    "ffmpeg", "-v", "error", "-i", str(file),
                    "-f", "s16le", "pipe:1",
                ], timeout=120))
            if rebuilt != frames:
                raise AssertionError("分段后的采样与原始采样不一致")
            mtimes = [file.stat().st_mtime_ns for file in files]
            again, _ = request(source, "prepare")
            if again != plan or mtimes != [file.stat().st_mtime_ns for file in files]:
                raise AssertionError("重复规划未复用现有分段")
            records = []
            for part, file in zip(parts, files):
                if part["silent"]:
                    continue
                result, elapsed = request(file, "recognize", part["start"])
                if not result.get("text", "").strip():
                    raise AssertionError("识别结果为空")
                rows = subprocess.check_output(["ps", "-axo", "pid,ppid,command"], text=True)
                pids = [int(fields[0]) for row in rows.splitlines()[1:]
                        if len(fields := row.strip().split(None, 2)) == 3
                        and int(fields[1]) == process.pid and str(helper) in fields[2]]
                if len(pids) != 1:
                    raise AssertionError("没有唯一常驻 Qwen 辅助进程")
                helper_pids.update(pids)
                records.append(dict(index=part["index"], start=part["start"],
                                    duration=part["duration"], seconds=elapsed, pid=pids[0], text=result["text"]))
                (output / "results.json").write_text(json.dumps(records, ensure_ascii=False, indent=2))
                print(f"第 {part['index'] + 1}/{len(parts)} 段完成，耗时 {elapsed} 秒，PID {pids[0]}", flush=True)
            if len(helper_pids) != 1:
                raise AssertionError("Qwen 进程未复用或没有可识别的非静音分段")
            print("通过：PCM 逐采样一致、分段计划复用、实际 Qwen 识别、同一辅助进程复用。")
            print("此检查不代表文字已人工核实；长测试由输入录音顺序拼接而成。")
        finally:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)
            # Qwen 的父进程监控会回收下级进程；临时产物留作检查，不清理生产缓存。


if __name__ == "__main__":
    main()
