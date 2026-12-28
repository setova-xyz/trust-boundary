// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CreatorFeeTermsV3} from "../src/CreatorFeeTermsV3.sol";

contract CreatorFeeTermsHarness {
    function validate(address wallet, uint16 creatorBps, uint24 poolPips) external pure {
        CreatorFeeTermsV3.validate(wallet, creatorBps, poolPips);
    }

    function fee(uint256 quoteUnits, uint16 creatorBps) external pure returns (uint256) {
        return CreatorFeeTermsV3.feeUnits(quoteUnits, creatorBps);
    }
}

contract CreatorFeeTermsV3Test {
    CreatorFeeTermsHarness private terms;

    function setUp() public {
        terms = new CreatorFeeTermsHarness();
    }

    function testAdditiveTenPercentOnTopOfOnePercentPoolFee() public view {
        terms.validate(address(0xBEEF), 1_000, 10_000);
        require(terms.fee(100_000_000, 1_000) == 10_000_000, "creator fee is 10 quote units");
        require(terms.fee(100_000_000, 0) == 0, "zero creator fee");
    }

    function testRejectsInvalidWalletAndRates() public {
        (bool walletOk,) = address(terms).call(abi.encodeCall(terms.validate, (address(0), 100, 10_000)));
        (bool creatorOk,) = address(terms).call(abi.encodeCall(terms.validate, (address(1), 1_001, 10_000)));
        (bool combinedOk,) = address(terms).call(abi.encodeCall(terms.validate, (address(1), 1_000, 900_000)));
        require(!walletOk && !creatorOk && !combinedOk, "must reject invalid fee terms");
    }

    function testFuzzFeeNeverExceedsTenPercent(uint128 units, uint16 bps) public view {
        if (bps > 1_000) return;
        uint256 fee = terms.fee(units, bps);
        require(fee <= uint256(units) / 10, "fee exceeds cap");
        require(fee * 10_000 <= uint256(units) * bps, "fee rounded up");
        require(uint256(units) * bps - fee * 10_000 < 10_000, "fee lost too much precision");
    }
}
