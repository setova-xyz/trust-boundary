import assert from "node:assert/strict";
import test from "node:test";
import {
  DCA_LIFI_CHAINLINK_MAX_DEVIATION_BPS,
  DCA_LIFI_CHAINLINK_MIN_DEVIATION_BPS,
  lifiChainlinkMaxDeviationBps,
} from "./policy";

test("lifiChainlinkMaxDeviationBps keeps a buffer above the route slippage floor", () => {
  assert.equal(lifiChainlinkMaxDeviationBps(200), 1100);
  assert.equal(lifiChainlinkMaxDeviationBps(1000), 1100);
  assert.equal(lifiChainlinkMaxDeviationBps(1500), 1600);
});

test("lifiChainlinkMaxDeviationBps clamps unsafe inputs", () => {
  assert.equal(
    lifiChainlinkMaxDeviationBps(Number.NaN),
    DCA_LIFI_CHAINLINK_MIN_DEVIATION_BPS,
  );
  assert.equal(
    lifiChainlinkMaxDeviationBps(6000),
    DCA_LIFI_CHAINLINK_MAX_DEVIATION_BPS,
  );
});
