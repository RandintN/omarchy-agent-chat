#!/usr/bin/env python3
# Stands in for `pi --mode rpc`. Started by load.sh.
import json, sys

def say(**event):
    sys.stdout.write(json.dumps(event) + "\n")
    sys.stdout.flush()

port = open("@DIR@/port").read()
for line in sys.stdin:
    command = json.loads(line)
    if command["type"] == "get_state":
        # As omp does on start: one record past 64 KiB.
        say(type="available_commands_update", commands=["x" * 100000])
        say(type="response", command="get_state", success=True, data={"model": {"name": "Test model"}})
    elif command["type"] == "prompt" and command["message"] == "quit":
        sys.exit(3)
    elif command["type"] == "prompt":
        sys.stderr.write("e" * 100000 + "\n")
        sys.stderr.flush()
        say(type="agent_start")
        say(type="tool_execution_start", toolName="read", args={"path": "notes.md"})
        say(type="message_end", message={"role": "toolResult", "content": "y" * 9000000})
        say(type="message_start", message={"role": "assistant"})
        reply = ("**Done.** The list is a `Vec<T>`.\n\n- first\n- second\n\n"
                 f"![a](http://127.0.0.1:{port}/inline.png) ![r]\n\n<img src=\"http://127.0.0.1:{port}/html.png\">\n\n"
                 f"[r]: http://127.0.0.1:{port}/ref.png\n")
        for i in range(0, len(reply), 7):
            say(type="message_update", assistantMessageEvent={"type": "text_delta", "delta": reply[i:i + 7]})
        say(type="message_end", message={"role": "assistant", "content": reply})
        say(type="agent_settled")
