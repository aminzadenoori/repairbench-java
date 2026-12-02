#!/usr/bin/env python3
"""Read configs/models.json, so shell scripts don't each parse it.

    models.py list [round]          model names, one per line (all, or only that round)
    models.py get <name> <field>    one field, e.g. tensor_parallel, hf_repo, min_vllm,
                                    request_extra (JSON: extra fields for every agent request)
    models.py args <name>           the model's vllm_args, one per line
"""
import json
import os
import sys
from pathlib import Path

# RB_MODELS_CONFIG: another models file (the tests use one with a stand-in model)
CONFIG = Path(os.environ.get("RB_MODELS_CONFIG") or Path(__file__).resolve().parent.parent / "configs" / "models.json")


def main(argv):
    models = json.loads(CONFIG.read_text())["models"]
    by_name = {m["name"]: m for m in models}
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip()); return 0
    cmd, rest = argv[0], argv[1:]
    if cmd == "list":
        for m in models:
            if not rest or str(m.get("round", 1)) == rest[0]:
                print(m["name"])
        return 0
    if not rest or rest[0] not in by_name:
        print(f"unknown model {rest[0] if rest else '(none)'}; known: {' '.join(by_name)}", file=sys.stderr)
        return 2
    m = by_name[rest[0]]
    if cmd == "get":
        default = {"tensor_parallel": 1, "round": 1, "min_vllm": ""}
        v = m.get(rest[1], default.get(rest[1], ""))
        print(json.dumps(v) if isinstance(v, (dict, list)) else v); return 0
    if cmd == "args":
        print("\n".join(m.get("vllm_args", []))); return 0
    print(f"unknown command {cmd}", file=sys.stderr); return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
