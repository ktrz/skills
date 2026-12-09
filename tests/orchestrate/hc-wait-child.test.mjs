// Tests for skills/workflow/orchestrate/scripts/hc-wait-child.sh — run with:
//   node --test "tests/orchestrate/*.test.mjs"
//
// A fake `hc` on PATH replays a scripted sequence of `hc get --json` answers,
// one per call (the last repeats). An answer carrying "_report": true makes the
// fake write the report (ending in END) at that moment, like a child finishing.
//
// Contract under test: the waiter ends only on a report whose last line is END,
// child exit, blocked/error status, or max-seconds. Status idle/done/null alone
// never ends it (pre-turn idle, done-with-backgrounded-work, opencode null),
// except idle at turn 0 for HC_WAIT_UNSENT seconds: the brief never got
// submitted → exit 6, and stopped (done, or idle after turn 0) on one turn for
// HC_WAIT_DONE seconds with no END → exit 7 (misnamed report, question). A
// live `WAITING <N>[s|m|h] <what>` last line holds that clock at zero.

import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const script = path.join(here, "..", "..", "skills", "workflow", "orchestrate", "scripts", "hc-wait-child.sh");

const FAKE_HC = `#!/usr/bin/env bash
d="$FAKE_HC_DIR"
case "$1" in
  get)
    n=$(cat "$d/n" 2>/dev/null || echo 0)
    total=$(wc -l < "$d/seq" | tr -d ' ')
    i=$(( n < total ? n + 1 : total ))
    echo $(( n + 1 )) > "$d/n"
    line=$(sed -n "\${i}p" "$d/seq")
    [[ "$line" == FAIL ]] && exit 1
    if [[ "$line" == *'"_report":true'* ]]; then printf 'did it\\nEND\\n' > "$d/report.md"; fi
    echo "$line"
    ;;
  wait)
    echo wait >> "$d/waits"
    # FAKE_WAIT_BLOCK=1: a child that keeps working; block for the full --timeout.
    [[ "\${FAKE_WAIT_FAIL:-}" == 1 ]] && exit 1
    if [[ "\${FAKE_WAIT_BLOCK:-}" == 1 ]]; then
      while [[ $# -gt 0 && "$1" != --timeout ]]; do shift; done
      sleep "\${2:-0}"
    fi
    ;;
  *) exit 1 ;;
esac
`;

function run(seq, { max = "20", prewrite, sidefile, env = {} } = {}) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "hc-wait-child-test-"));
  writeFileSync(path.join(dir, "hc"), FAKE_HC);
  chmodSync(path.join(dir, "hc"), 0o755);
  writeFileSync(path.join(dir, "seq"), seq.map((s) => (typeof s === "string" ? s : JSON.stringify(s))).join("\n") + "\n");
  if (prewrite !== undefined) writeFileSync(path.join(dir, "report.md"), prewrite);
  if (sidefile !== undefined) writeFileSync(path.join(dir, sidefile), "report under another name\n");
  const r = spawnSync("bash", [script, "kid", path.join(dir, "report.md"), max], {
    encoding: "utf8",
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, FAKE_HC_DIR: dir, HC_WAIT_POLL: "0", ...env },
    timeout: 15000,
  });
  return { code: r.status, out: r.stdout, err: r.stderr, dir };
}

const live = (status, turn, extra = {}) => ({
  state: "live",
  status: status === null ? null : { state: status },
  turn,
  records: { r1: { state: "done" } }, // nested decoy: grepping "state" would misread
  ...extra,
});

test("pre-turn idle (turn 0) does not end the wait; report END does", () => {
  const r = run([live("idle", 0), live("idle", 0), live("working", 0), live("done", 1, { _report: true })]);
  assert.equal(r.code, 0, r.out + r.err);
  assert.match(r.out, /kid done/);
});

test("idle at turn 0 past HC_WAIT_UNSENT → exit 6 with enter hint", () => {
  const r = run([live("idle", 0)], { env: { HC_WAIT_UNSENT: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 6, r.out + r.err);
  assert.match(r.out, /hc keys kid enter/);
});

test("HC_WAIT_UNSENT=0 disables the unsent check", () => {
  const r = run([live("idle", 0)], { max: "2", env: { HC_WAIT_UNSENT: "0", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
});

test("idle at turn 1 (after a turn) never counts as unsent", () => {
  const r = run([live("idle", 1)], { max: "2", env: { HC_WAIT_UNSENT: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
});

test("idle-at-turn-0 clock resets once the child works", () => {
  // Polls ~1 s apart while idle; working polls return at once (fake hc wait).
  // Idle spans: t0–t1, then t2–t3. Without the reset, t3 − t0 = 3 hits the
  // threshold and exits 6; with it, the second span is only 1 s.
  const seq = [live("idle", 0), live("idle", 0), live("working", 0), live("idle", 0), live("idle", 0), live("done", 1, { _report: true })];
  const r = run(seq, { env: { HC_WAIT_UNSENT: "3", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 0, r.out + r.err);
});

test("done with no report (child backgrounded work) keeps waiting", () => {
  const r = run([live("done", 1), live("done", 1), live("done", 1), live("done", 2, { _report: true })]);
  assert.equal(r.code, 0, r.out + r.err);
});

test("status null (no OSC status, e.g. opencode) keeps waiting until report", () => {
  const r = run([live(null, 0), live(null, 0), live(null, 0, { _report: true })]);
  assert.equal(r.code, 0, r.out + r.err);
});

test("nested records.*.state = done is not mistaken for completion", () => {
  const r = run([live("working", 0)], { max: "1" });
  assert.equal(r.code, 124, r.out + r.err);
});

test("report present without END is not done", () => {
  const r = run([live("idle", 1)], { max: "1", prewrite: "partial\n" });
  assert.equal(r.code, 124, r.out + r.err);
});

test("report ending END without trailing newline counts as done", () => {
  const r = run([live("idle", 1)], { prewrite: "x\nEND" });
  assert.equal(r.code, 0, r.out + r.err);
});

test("child exited without END → exit 2", () => {
  const r = run([live("working", 1), { state: "exited", status: null, turn: 1 }]);
  assert.equal(r.code, 2, r.out + r.err);
  assert.match(r.out, /exited without END/);
});

test("blocked → exit 4 with attach hint", () => {
  const r = run([live("blocked", 0)]);
  assert.equal(r.code, 4);
  assert.match(r.out, /hc attach kid/);
});

test("error status → exit 5", () => {
  assert.equal(run([live("error", 1)]).code, 5);
});

test("unknown child → exit 3", () => {
  assert.equal(run(["FAIL"]).code, 3);
});

test("working uses hc wait, not polling", () => {
  const r = run([live("working", 0), live("done", 1, { _report: true })]);
  assert.equal(r.code, 0);
  assert.ok(require_waits(r.dir) >= 1);
});

test("blocking hc wait is capped by the remaining max-seconds", () => {
  const t0 = Date.now();
  const r = run([live("working", 0)], { max: "2", env: { FAKE_WAIT_BLOCK: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
  assert.ok(Date.now() - t0 < 6000, `took ${Date.now() - t0} ms`);
});

test("polling sleep is capped by the remaining max-seconds", () => {
  const t0 = Date.now();
  const r = run([live("idle", 1)], { max: "2", env: { HC_WAIT_POLL: "60" } });
  assert.equal(r.code, 124, r.out + r.err);
  assert.ok(Date.now() - t0 < 6000, `took ${Date.now() - t0} ms`);
});

test("failing hc wait falls back to a capped sleep and stops at max-seconds", () => {
  const t0 = Date.now();
  const r = run([live("working", 0)], { max: "2", env: { FAKE_WAIT_FAIL: "1", HC_WAIT_POLL: "60" } });
  assert.equal(r.code, 124, r.out + r.err);
  assert.ok(Date.now() - t0 < 3500, `took ${Date.now() - t0} ms`);
});

test("done on one turn past HC_WAIT_DONE, misnamed report → exit 7 naming it", () => {
  const r = run([live("done", 1)], { env: { HC_WAIT_DONE: "2", HC_WAIT_POLL: "1" }, sidefile: "apperror.md" });
  assert.equal(r.code, 7, r.out + r.err);
  assert.match(r.out, /no report at .*report\.md/);
  assert.match(r.out, /changed near it: .*apperror\.md/);
});

test("idle after turn 0 past HC_WAIT_DONE, unfinished report → exit 7", () => {
  const r = run([live("idle", 2)], { prewrite: "partial\n", env: { HC_WAIT_DONE: "2", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 7, r.out + r.err);
  assert.match(r.out, /exists, last line not END/);
});

test("stopped clock resets on working, then a new turn", () => {
  // Polls ~1 s apart. done@1 for t0–t2, then working, then done@2 from t3 to
  // t6. Without the reset the span reaches 5 s near t5 and exits 7; with it the
  // done@2 span stays under 5 s even with SECONDS' whole-second rounding.
  const seq = [live("done", 1), live("done", 1), live("done", 1), live("working", 2), live("done", 2), live("done", 2), live("done", 2), live("done", 2, { _report: true })];
  const r = run(seq, { env: { HC_WAIT_DONE: "5", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 0, r.out + r.err);
});

test("stopped clock resets on a new turn with no working poll between", () => {
  // Polls ~1 s apart: done@1 t0–t4, done@2 t5–t7, report on t8. With the turn
  // reset the done@2 span stays under 6 s; without it the span reaches 6 s by
  // t7 and exits 7 before the report lands.
  const seq = [...Array(5).fill(live("done", 1)), ...Array(3).fill(live("done", 2)), live("done", 2, { _report: true })];
  const r = run(seq, { env: { HC_WAIT_DONE: "6", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 0, r.out + r.err);
});

test("status null never counts as stopped", () => {
  const r = run([live(null, 1)], { max: "3", env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
});

test("HC_WAIT_DONE=0 disables the stopped check", () => {
  const r = run([live("done", 1)], { max: "2", env: { HC_WAIT_DONE: "0", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
});

test("END followed by blank lines counts as done", () => {
  const r = run([live("done", 1)], { prewrite: "x\nEND\n\n  \n" });
  assert.equal(r.code, 0, r.out + r.err);
});

test("END followed by CRLF blank lines counts as done", () => {
  const r = run([live("done", 1)], { prewrite: "x\r\nEND\r\n\r\n" });
  assert.equal(r.code, 0, r.out + r.err);
});

test("END written during the poll that reaches HC_WAIT_DONE → exit 0, not 7", () => {
  // The second hc get writes the report: the top-of-loop check already ran,
  // and this poll is the one where the stopped clock reaches the threshold.
  const r = run([live("done", 1), live("done", 1, { _report: true })], { env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 0, r.out + r.err);
  assert.match(r.out, /kid done/);
});

test("live WAITING line holds the stopped clock: no exit 7", () => {
  const r = run([live("done", 1)], { max: "3", prewrite: "started render\nWAITING 10m render of scene 3\n", env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 124, r.out + r.err);
});

test("expired WAITING line → exit 7 naming it", () => {
  const r = run([live("done", 1)], { max: "10", prewrite: "WAITING 1s render\r\n", env: { HC_WAIT_DONE: "2", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 7, r.out + r.err);
  assert.match(r.out, /says WAITING 1s render, past that time/);
});

test("WAITING durations with leading zeros are decimal, not octal", () => {
  for (const [line, left] of [["WAITING 08m render", "8m"], ["WAITING 010m render", "10m"], ["WAITING 09s render", "1m"]]) {
    const r = run([live("done", 1)], { max: "2", prewrite: line + "\n", env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
    assert.equal(r.code, 124, line + ": " + r.out + r.err);
    assert.match(r.out, new RegExp("WAITING hold has " + left + " left"), line);
  }
});

test("exit 124 with no live WAITING hold says nothing about one", () => {
  const r = run([live("done", 1)], { max: "1", prewrite: "partial\n" });
  assert.equal(r.code, 124, r.out + r.err);
  assert.doesNotMatch(r.out, /WAITING hold/);
});

test("leading-zero settings are decimal: no arithmetic errors", () => {
  const r = run([live("done", 1)], { max: "02", env: { HC_WAIT_DONE: "08", HC_WAIT_UNSENT: "09", HC_WAIT_POLL: "01" } });
  assert.equal(r.code, 124, r.out + r.err);
  assert.doesNotMatch(r.err, /value too great|syntax error/);
});

test("non-numeric HC_WAIT_POLL → exit 64", () => {
  const r = run([live("done", 1)], { env: { HC_WAIT_POLL: "fast" } });
  assert.equal(r.code, 64, r.out + r.err);
});

test("HC_WAIT_DONE grace starts when the WAITING hold ends, not at the last poll before", () => {
  // Polls 3 s apart, hold 2 s, grace 3 s. Counting from the poll before expiry
  // exits at ~3 s; counting from the hold's end needs at least 5 s.
  const t0 = Date.now();
  const r = run([live("done", 1)], { prewrite: "WAITING 2s render\n", env: { HC_WAIT_DONE: "3", HC_WAIT_POLL: "3" } });
  assert.equal(r.code, 7, r.out + r.err);
  assert.ok(Date.now() - t0 >= 4500, `exit 7 after ${Date.now() - t0} ms`);
});

test("exit 124 lists a job still running under a local child", () => {
  const job = spawn("bash", ["-c", "sleep 30 & wait"], { stdio: "ignore" });
  try {
    const r = run([live("done", 1, { pid: job.pid, argv: ["bash"] })], { max: "1", prewrite: "WAITING 1s render\n" });
    assert.equal(r.code, 124, r.out + r.err);
    assert.match(r.out, /still running under it: sleep 30 \(/);
  } finally {
    spawnSync("pkill", ["-P", String(job.pid)]);
    job.kill();
  }
});

test("malformed WAITING line (no duration) does not hold the clock", () => {
  const r = run([live("done", 1)], { prewrite: "WAITING soon\n", env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
  assert.equal(r.code, 7, r.out + r.err);
  assert.match(r.out, /exists, last line not END/);
  assert.doesNotMatch(r.out, /past that time/);
});

test("exit 7 lists a job still running under a local child", () => {
  const job = spawn("bash", ["-c", "sleep 30 & wait"], { stdio: "ignore" });
  try {
    const r = run([live("done", 1, { pid: job.pid, argv: ["bash"] })], { env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
    assert.equal(r.code, 7, r.out + r.err);
    assert.match(r.out, /still running under it: sleep 30 \(/);
  } finally {
    spawnSync("pkill", ["-P", String(job.pid)]);
    job.kill();
  }
});

test("no process hint for a terminal on another machine", () => {
  const job = spawn("bash", ["-c", "sleep 30 & wait"], { stdio: "ignore" });
  try {
    const r = run([live("done", 1, { pid: job.pid, argv: ["bash"], machine: "box" })], { env: { HC_WAIT_DONE: "1", HC_WAIT_POLL: "1" } });
    assert.equal(r.code, 7, r.out + r.err);
    assert.doesNotMatch(r.out, /still running/);
  } finally {
    spawnSync("pkill", ["-P", String(job.pid)]);
    job.kill();
  }
});

test("missing args → exit 64", () => {
  const r = spawnSync("bash", [script, "kid"], { encoding: "utf8" });
  assert.equal(r.status, 64);
});

import { readFileSync, existsSync } from "node:fs";
function require_waits(dir) {
  const p = path.join(dir, "waits");
  return existsSync(p) ? readFileSync(p, "utf8").trim().split("\n").length : 0;
}
