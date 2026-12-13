import assert from "node:assert/strict";
import test from "node:test";
import { hyperCoreHookData } from "../src/cctp.js";
import { screenDeposit } from "../src/screening.js";

test("CCTP hook data matches the worked example in CCTP.md and the program's layout", () => {
  const hex = hyperCoreHookData("0xeD5772485AAf2ea4510B611644834418F3Dad982", "perp").toString("hex");
  assert.equal(hex, "636374702d666f72776172640000000000000000000000000000000000000018ed5772485aaf2ea4510b611644834418f3dad98200000000");
});

test("screening refuses a listed depositor and allows others", () => {
  const list = new Set(["Bad1111111111111111111111111111111111111111"]);
  assert.equal(screenDeposit("Bad1111111111111111111111111111111111111111", list).allowed, false);
  assert.equal(screenDeposit("Good111111111111111111111111111111111111111", list).allowed, true);
});
