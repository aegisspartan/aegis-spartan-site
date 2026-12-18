import test from "node:test";
import assert from "node:assert/strict";
import { isRosOriginActivity } from "./src/tracking.js";

test("recognizes the ROS Origin game activity case-insensitively", () => {
  assert.equal(isRosOriginActivity([{ name: "ROS Origin", type: 0 }]), true);
  assert.equal(isRosOriginActivity([{ name: "rules of survival", type: 0 }]), true);
});

test("does not count a custom status or a different game as play time", () => {
  assert.equal(isRosOriginActivity([{ name: "ROS Origin", type: 4 }]), false);
  assert.equal(isRosOriginActivity([{ name: "ROS Reborn", type: 0 }]), false);
  assert.equal(isRosOriginActivity([]), false);
  assert.equal(isRosOriginActivity(undefined), false);
});
