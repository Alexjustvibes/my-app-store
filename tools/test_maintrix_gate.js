// Plain-node checks for the Maintrix side-scroll and welcome-gate fixes (no deps, no network).
// Run from the repo root:  node tools/test_maintrix_gate.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");

const src = fs.readFileSync(path.join(__dirname, "..", "app.js"), "utf8");
let failed = 0;
function test(name, fn) {
  try {
    fn();
    console.log("ok   " + name);
  } catch (e) {
    failed++;
    console.log("FAIL " + name + "\n     " + e.message);
  }
}

// Source text of `function <name>(...) { ... }` (brace matching; fine for these small functions).
function fnSource(name) {
  const m = new RegExp("(?:async )?function " + name + "\\(").exec(src);
  assert.ok(m, name + " not found");
  let i = src.indexOf("{", m.index);
  let depth = 0;
  for (let j = i; j < src.length; j++) {
    if (src[j] === "{") depth++;
    else if (src[j] === "}" && --depth === 0) return src.slice(m.index, j + 1);
  }
  throw new Error("unbalanced braces in " + name);
}

test("app.js parses", () => {
  new vm.Script(src, { filename: "app.js" });
});

test("no automatic push sheet 5 s after sign-in/boot", () => {
  assert.ok(!/setTimeout\(\(\) => \{\s*_0x7e2a30\(\)[^]*?\}, 5000\)/.test(src), "5000 ms _0x7e2a30 trigger still present");
  assert.ok(!/setTimeout\(_0x7e2a30, 15000\)/.test(src), "15 s retry still present");
  const push = fnSource("_0x7e2a20");
  assert.ok(push.includes("Turn on push notifications?"), "push sheet function changed unexpectedly");
  assert.ok(/addEventListener\("mx:sent"[^]*?_0x7e2a20\(\)/.test(src), "first-message push prompt is gone");
});

test("_mxResetSideScroll exists and runs on sheet open/close and thread open", () => {
  const reset = fnSource("_mxResetSideScroll");
  ["scrollingElement", "\"sheetScrim\"", "\"subscreen\"", "\"sheet\"", ".frame", "visualViewport", "scale"].forEach(s =>
    assert.ok(reset.includes(s), "_mxResetSideScroll does not handle " + s));
  const close = fnSource("_0x2f9605");
  assert.ok(close.includes("_mxResetSideScroll"), "sheet close does not reset side scroll");
  assert.ok(/style\.transition = ""/.test(close), "sheet close leaves an inline transition on #sheet");
  assert.ok(fnSource("_0x38376d").includes("_mxResetSideScroll"), "sheet open does not reset side scroll");
  assert.ok(/classList\.add\("thread-open"\);\s*\}\s*_mxResetSideScroll\(\)/.test(src), "thread open does not reset side scroll");
  assert.ok(/document\.addEventListener\("scroll", _mxE =>/.test(src), "capturing scroll guard missing");
});

test("mx.walk no longer forces the welcome gate before the server check", () => {
  const ob = fnSource("_0x7e2a01");
  const walk = ob.indexOf("\"mx.walk\"");
  const msgs = ob.indexOf("from(\"messages\")");
  const posts = ob.indexOf("from(\"posts\")");
  const created = ob.indexOf("created_at");
  const decide = ob.indexOf("_mxIsOnboarded(");
  const gate = ob.indexOf("_0x7e2a00 = true");
  [walk, msgs, posts, created, decide, gate].forEach((i, n) => assert.ok(i >= 0, "missing piece #" + n));
  assert.ok(walk < msgs && msgs < posts && posts < created && created < decide && decide < gate,
    "the gate is set before the messages/posts/created_at check");
  assert.strictEqual(ob.split("_0x7e2a00 = true").length - 1, 1, "more than one path forces the gate");
  assert.ok(!/catch \{\s*_0x7e2a00 = true/.test(ob), "a failed check locks the gate");
});

test("feed gate is suppressed for onboarded accounts and not shown while checking", () => {
  const ui = fnSource("_0x7e2a02");
  assert.ok(/_0x7e2a09 = !_mxOnboarded &&/.test(ui), "feed gate ignores the onboarded check");
  assert.ok(!ui.includes("getItem(\"mx.feedTip\") !== \"1\""), "device-global feedTip clause still gates existing users");
  assert.ok(ui.includes("_0x7e2a00 === false"), "feed gate can show while checking");
  assert.ok(/\}, 8000\);/.test(ui), "Skip button does not appear after 8 s");
});

test("_mxIsOnboarded decision", () => {
  const ctx = {};
  vm.runInNewContext(fnSource("_mxIsOnboarded") + ";this.f=_mxIsOnboarded;", ctx);
  const f = ctx.f;
  const now = Date.parse("2026-12-07T12:00:00Z");
  const h = 3600 * 1000;
  assert.strictEqual(f(0, 0, now - 1 * h, now), false, "brand-new account");
  assert.strictEqual(f(0, 0, now - 47 * h, now), false, "47 h old, no activity");
  assert.strictEqual(f(0, 0, now - 49 * h, now), true, "49 h old");
  assert.strictEqual(f(3, 0, now - 1 * h, now), true, "has messages");
  assert.strictEqual(f(0, 1, now - 1 * h, now), true, "has a post");
  assert.strictEqual(f(null, null, now - 1 * h, now), false, "null counts");
  assert.strictEqual(f(0, 0, 0, now), false, "unknown created_at alone is not onboarded");
});

if (failed) {
  console.log("\n" + failed + " test(s) failed");
  process.exit(1);
}
console.log("\nall passed");
