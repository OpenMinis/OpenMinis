#!/usr/bin/env python3
"""JSON params for run_malloc_diag.sh's debug RPCs (FEAT-261030-03).

  rpc_json.py create <baseURL>                 provider.instances.create
  rpc_json.py update <instanceId> <baseURL>    provider.instances.update
  rpc_json.py model <instanceId>               provider.models.add
  rpc_json.py prompt <text> <entryId> [sid]    chat.prompt (wait=true)
  rpc_json.py shell <command> [timeout]        debug.shellExecute
The API key is a dummy: the mock accepts any key.
"""
import json, sys

kind, args = sys.argv[1], sys.argv[2:]
if kind == "create":
    out = {"providerType": "openAI", "label": "Malloc diag mock", "apiKey": "sk-mock-malloc-diag",
           "customBaseURL": args[0], "appendV1Suffix": True, "seedBuiltInModels": False}
elif kind == "update":
    out = {"instanceId": args[0], "customBaseURL": args[1], "isEnabled": True}
elif kind == "model":
    out = {"instanceId": args[0], "modelId": "mock-malloc-diag", "displayName": "Mock malloc diag"}
elif kind == "prompt":
    out = {"prompt": args[0], "modelEntryId": args[1], "wait": True, "waitTimeout": 90}
    if len(args) > 2 and args[2]:
        out["sessionId"] = args[2]
elif kind == "shell":
    out = {"command": args[0], "timeout": float(args[1]) if len(args) > 1 else 60}
else:
    sys.exit(f"unknown kind {kind}")
print(json.dumps(out))
