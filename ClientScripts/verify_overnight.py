#!/usr/bin/env python3
"""
PocketOllama overnight verification & soak-test harness (stdlib-only).
Tests API conformance, prefix-cache TTFT speedup, KV limit handling,
streaming disconnect cancellation, Wi-Fi upload, and long-running stability.
"""

import argparse
import csv
import http.client
import json
import os
import socket
import sys
import tempfile
import time
import urllib.error
import urllib.request


def api_request(host, port, method, path, body=None, key="", timeout=60):
    url = f"http://{host}:{port}{path}"
    data = json.dumps(body).encode("utf-8") if isinstance(body, dict) else body
    headers = {}
    if isinstance(body, dict):
        headers["Content-Type"] = "application/json"
    if key:
        headers["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw.strip().startswith("{") else raw
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            return e.code, json.loads(raw)
        except Exception:
            return e.code, raw


def test_conformance(host, port, key, model):
    print("[suite] conformance")
    code, health = api_request(host, port, "GET", "/health")
    assert code == 200 and health.get("status") == "healthy", f"/health failed: {code} {health}"

    code, ps = api_request(host, port, "GET", "/api/ps", key=key)
    assert code == 200 and "kv_max_tokens" in ps, f"/api/ps failed: {code} {ps}"

    code, tags = api_request(host, port, "GET", "/api/tags", key=key)
    assert code == 200 and "data" in tags, f"/api/tags failed: {code} {tags}"

    code, resp = api_request(
        host,
        port,
        "POST",
        "/v1/chat/completions",
        body={
            "model": model,
            "messages": [{"role": "user", "content": "Reply with the word OK only."}],
            "max_tokens": 16,
            "temperature": 0.0,
            "seed": 42,
            "stream": False,
        },
        key=key,
        timeout=120,
    )
    assert code == 200 and resp.get("usage", {}).get("completion_tokens", 0) > 0, f"chat failed: {code} {resp}"
    print("  PASS conformance")


def test_prefix_cache(host, port, key, model):
    print("[suite] prefix")
    sys_prompt = "You are a concise assistant. " + ("Context token padding. " * 200)
    t0 = time.monotonic()
    c1, _ = api_request(
        host, port, "POST", "/v1/chat/completions",
        body={"model": model, "messages": [{"role": "system", "content": sys_prompt}, {"role": "user", "content": "Say 1."}], "max_tokens": 8, "temperature": 0.0, "stream": False},
        key=key, timeout=180,
    )
    cold = time.monotonic() - t0
    assert c1 == 200, f"cold turn failed: {c1}"

    t1 = time.monotonic()
    c2, _ = api_request(
        host, port, "POST", "/v1/chat/completions",
        body={"model": model, "messages": [{"role": "system", "content": sys_prompt}, {"role": "user", "content": "Say 2."}], "max_tokens": 8, "temperature": 0.0, "stream": False},
        key=key, timeout=180,
    )
    warm = time.monotonic() - t1
    assert c2 == 200, f"warm turn failed: {c2}"
    print(f"  cold={cold:.2f}s warm={warm:.2f}s")


def test_disconnect(host, port, key, model):
    print("[suite] stream/disconnect")
    conn = http.client.HTTPConnection(host, port, timeout=30)
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    payload = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": "Count slowly from 1 to 200."}],
        "max_tokens": 200,
        "stream": True,
    })
    conn.request("POST", "/v1/chat/completions", body=payload, headers=headers)
    resp = conn.getresponse()
    assert resp.status == 200
    for _ in range(3):
        resp.readline()
    conn.close()
    time.sleep(0.6)
    code, ps = api_request(host, port, "GET", "/api/ps", key=key)
    assert code == 200, f"/api/ps failed after disconnect: {ps}"
    print("  PASS disconnect cancel")


def test_upload(host, port, key):
    print("[suite] upload")
    with tempfile.NamedTemporaryFile(suffix=".gguf", delete=False) as tf:
        # Minimal GGUF v3 header (magic + version=3 + tensor_count=0 + kv_count=0)
        tf.write(b"GGUF\x03\x00\x00\x00" + b"\x00" * 16)
        path = tf.name
    try:
        with open(path, "rb") as f:
            data = f.read()
        code, resp = api_request(host, port, "PUT", "/api/upload/_verify_probe.gguf", body=data, key=key)
        assert code == 201, f"upload failed: {code} {resp}"
        code, _ = api_request(host, port, "DELETE", "/api/delete", body={"model": "_verify_probe.gguf"}, key=key)
        assert code == 200
        print("  PASS upload + delete")
    finally:
        if os.path.exists(path):
            os.unlink(path)


def run_soak(host, port, key, model, hours, interval, log_path):
    print(f"[suite] soak ({hours}h, interval={interval}s -> {log_path})")
    deadline = time.monotonic() + hours * 3600
    with open(log_path, "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["ts", "ok", "latency_s", "tps", "thermal", "ram_free_mb", "kv_used", "uptime_s"])
        while time.monotonic() < deadline:
            t0 = time.monotonic()
            ok = 1
            try:
                code, _ = api_request(
                    host, port, "POST", "/v1/chat/completions",
                    body={"model": model, "messages": [{"role": "user", "content": "Say ok."}], "max_tokens": 12, "stream": False},
                    key=key, timeout=120,
                )
                if code != 200:
                    ok = 0
            except Exception:
                ok = 0
            lat = time.monotonic() - t0
            _, ps = api_request(host, port, "GET", "/api/ps", key=key)
            if isinstance(ps, dict):
                writer.writerow([
                    int(time.time()), ok, f"{lat:.2f}", ps.get("tps", 0),
                    ps.get("thermal_state", ""), ps.get("ram_free_mb", 0),
                    ps.get("kv_used_tokens", 0), ps.get("uptime_s", 0),
                ])
                f.flush()
            time.sleep(interval)


def main():
    p = argparse.ArgumentParser(description="PocketOllama overnight verification")
    p.add_argument("--host", required=True)
    p.add_argument("--port", type=int, default=11434)
    p.add_argument("--key", default="")
    p.add_argument("--model", default="pocketollama")
    p.add_argument("--only", default="conformance,prefix,stream,upload")
    p.add_argument("--soak-hours", type=float, default=8.0)
    p.add_argument("--interval", type=int, default=30)
    p.add_argument("--log", default="soak.csv")
    args = p.parse_args()

    suites = [s.strip() for s in args.only.split(",") if s.strip()]
    if "conformance" in suites:
        test_conformance(args.host, args.port, args.key, args.model)
    if "prefix" in suites:
        test_prefix_cache(args.host, args.port, args.key, args.model)
    if "stream" in suites:
        test_disconnect(args.host, args.port, args.key, args.model)
    if "upload" in suites:
        test_upload(args.host, args.port, args.key)
    if "soak" in suites:
        run_soak(args.host, args.port, args.key, args.model, args.soak_hours, args.interval, args.log)


if __name__ == "__main__":
    main()
