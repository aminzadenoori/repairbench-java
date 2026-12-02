#!/usr/bin/env python3
"""Ask the model one short question and check that an answer comes back (standard library).

    python3 ping_model.py <base-url, e.g. http://127.0.0.1:8000/v1> <model-name>

Prints one JSON line {"ok": true, "model": ..., "answer": ...}; exit 0 if the model answered.
Used by agent/in_container.sh --ping, i.e. through the same forwarder the agent uses.
"""
import json
import sys
import urllib.request

url, model = sys.argv[1].rstrip("/"), sys.argv[2]
body = json.dumps({"model": model, "max_tokens": 32, "temperature": 0,
                   "messages": [{"role": "user", "content": "Reply with the single word OK."}]}).encode()
req = urllib.request.Request(url + "/chat/completions", data=body, headers={"Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=600) as r:
        msg = json.load(r)["choices"][0]["message"]
    # The question is whether the model is reachable: any well-formed reply counts, also one
    # whose few tokens all went to reasoning (content null, e.g. DeepSeek-V4 with a reasoning parser).
    answer = (msg.get("content") or msg.get("reasoning_content") or msg.get("reasoning") or "").strip()
    ok = msg.get("role") == "assistant" or bool(answer) or bool(msg.get("tool_calls"))
    print(json.dumps({"ok": ok, "model": model, "answer": answer[:80]}))
    sys.exit(0 if ok else 1)
except Exception as e:  # noqa: BLE001 - report any failure as a result line
    print(json.dumps({"ok": False, "model": model, "error": f"{type(e).__name__}: {e}"[:300]}))
    sys.exit(1)
