// node --test tests/
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import vm from "node:vm"

const at = name => new URL("../" + name, import.meta.url)
function load(name) {
  const context = {}
  vm.runInNewContext(readFileSync(at(name), "utf8").replace(".pragma library", ""), context)
  return context
}
const stream = load("Stream.js")
const adapters = load("ChatAdapters.js")
const same = (a, b) => assert.deepEqual(JSON.parse(JSON.stringify(a)), b)
const events = (adapter, ...lines) => lines.flatMap(l => [...adapter.translate(typeof l === "string" ? l : JSON.stringify(l))])

test("lines are the same however they are cut", () => {
  const big = "x".repeat(120000)
  const text = `one\n${big}\n\nthree\nunfinished`
  for (const size of [1000, 4096, 65536, 1e9]) {
    const got = []
    const read = stream.lineReader(200000, l => got.push(l))
    for (let i = 0; i < text.length; i += size) read(text.slice(i, i + size))
    assert.deepEqual(got, ["one", big, "", "three"])
  }
})

test("a line past the limit is skipped, told once, and the next is whole", () => {
  for (const size of [7, 50, 1e9]) {
    const got = []
    let told = 0
    const read = stream.lineReader(100, l => got.push(l), () => told++)
    const text = `a\n${"x".repeat(500)}\nb\n${"y".repeat(500)}\nc\n`
    for (let i = 0; i < text.length; i += size) read(text.slice(i, i + size))
    assert.deepEqual(got, ["a", "b", "c"])
    assert.equal(told, 1)
  }
})

test("a long record is read in time that grows with its length", () => {
  const chunk = "z".repeat(4096)
  let length = 0
  const read = stream.lineReader(8388608, l => { length = l.length })
  const start = performance.now()
  for (let i = 0; i < 2000; i++) read(chunk)
  read("\n")
  assert.equal(length, 8192000)
  assert.ok(performance.now() - start < 500)
})

test("Markdown is left without images or tags, and copies as it was", () => {
  const text = "![a](http://x/y.png) ![a][b] <img src='http://x'> `vec![1]` Vec<T> </b> <!-- c --> 1 < 2 wow!"
  const inert = stream.inertMarkdown(text)
  assert.doesNotMatch(inert, /!\[|<[A-Za-z\/!?]/)
  assert.equal(stream.plain(inert), text)
})

test("pi: a run with a tool", () => {
  const pi = adapters.adapterFor("pi")
  same(events(pi, { type: "agent_start" }, { type: "message_start", message: { role: "assistant" } },
    { type: "message_update", assistantMessageEvent: { type: "text_delta", delta: "hi" } },
    { type: "tool_execution_start", toolName: "bash", args: { command: "ls\n  -la" } },
    { type: "agent_end", willRetry: true }, { type: "agent_settled" }, "not json", "[]", "null"),
  [{ kind: "stream_start" }, { kind: "assistant_reset" }, { kind: "text", delta: "hi" },
    { kind: "tool", name: "bash", detail: "ls -la" }, { kind: "settled" }])
  assert.equal(pi.prompt("x", true).streamingBehavior, "steer")
})

test("a dialog is answered as cancelled", () => {
  const pi = adapters.adapterFor("omp")
  same(events(pi, { type: "extension_ui_request", id: "7", method: "confirm" }).map(e => e.kind), ["dialog", "system"])
  same(pi.cancelDialog("7"), { type: "extension_ui_response", id: "7", cancelled: true })
})

test("agy: reply, long tool detail and failure", () => {
  const agy = adapters.adapterFor("antigravity")
  assert.equal(agy.id, "agy")
  same(events(agy, "a notice", { event: "step_update", step_update: { step_type: "agent_response", step_index: 1, text_delta: "a" } }),
    [{ kind: "assistant_reset" }, { kind: "text", delta: "a" }])
  const [tool] = events(agy, { event: "step_update", step_update: { step_type: "tool", state: "ACTIVE", tool_name: "run", tool_info: { parameters: { CommandLine: "x".repeat(9000) } } } })
  assert.equal(tool.detail.length, 200)
  same(events(agy, { event: "result", result: { status: "ERROR" } }), [{ kind: "error", key: "agentError" }, { kind: "settled" }])
})

test("agents that cannot chat say why", () => {
  assert.deepEqual(["claude", "muse", "", "whatever"].map(n => adapters.adapterFor(n).reason), ["pending", "oneShot", "unknown", "unknown"])
})

test("every translation has every string", () => {
  const keys = l => Object.keys(JSON.parse(readFileSync(at(`i18n/${l}.json`), "utf8"))).sort()
  assert.deepEqual(keys("pt-BR"), keys("en"))
})
