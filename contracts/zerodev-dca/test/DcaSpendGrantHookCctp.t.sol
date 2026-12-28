// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DcaSpendGrantHook} from "../src/DcaSpendGrantHook.sol";
import {DcaHookProxy} from "../src/DcaHookProxy.sol";

interface Vm {
    function warp(uint256 newTimestamp) external;
    function expectRevert(bytes4 revertData) external;
}

contract MockToken {
    mapping(address => uint256) public balanceOf;

    function setBalance(address account, uint256 amount) external {
        balanceOf[account] = amount;
    }
}

/// @dev Stands in for the Kernel account: every hook call arrives with the account as `msg.sender`.
contract CctpAccount {
    function setGrant(DcaSpendGrantHook hook, bytes32 grantId, DcaSpendGrantHook.SpendGrant calldata grant) external {
        hook.setGrant(grantId, grant);
    }

    function setSolanaMintRecipient(DcaSpendGrantHook hook, bytes32 recipient) external {
        hook.setSolanaMintRecipient(recipient);
    }

    function pre(DcaSpendGrantHook hook, bytes calldata kernelCall) external returns (bytes memory) {
        return hook.preCheck(address(0), 0, kernelCall);
    }

    function post(DcaSpendGrantHook hook, bytes calldata hookData) external {
        hook.postCheck(hookData);
    }

    function setCctpTokenMessenger(DcaSpendGrantHook hook, address messenger) external {
        hook.setCctpTokenMessenger(messenger);
    }

    function setCctpMaxFee(DcaSpendGrantHook hook, uint16 bps, uint256 flat) external {
        hook.setCctpMaxFee(bps, flat);
    }
}

/// MODE_CCTP_SOLANA: a session key may burn Base USDC through Circle CCTP v2 only into the Solana
/// USDC token account the account registered for itself, within the grant's spend bounds.
contract DcaSpendGrantHookCctpTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant APPROVE = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant TAG_ROUTE = bytes4(keccak256("tagRoute(bytes32)"));
    bytes4 private constant DEPOSIT_FOR_BURN =
        bytes4(keccak256("depositForBurn(uint256,uint32,bytes32,address,bytes32,uint256,uint32)"));
    bytes4 private constant DEPOSIT_FOR_BURN_WITH_HOOK =
        bytes4(keccak256("depositForBurnWithHook(uint256,uint32,bytes32,address,bytes32,uint256,uint32,bytes)"));

    uint8 private constant MODE_SWAP = 2;
    uint8 private constant MODE_CCTP_SOLANA = 3;
    uint32 private constant SOLANA = 5;
    uint256 private constant SPEND = 10_000_000; // $10, 6dp
    bytes32 private constant GRANT = keccak256("solana-funding");
    /// A Solana USDC token account, as 32 bytes.
    bytes32 private constant ATA = bytes32(uint256(0x45a4e1f1c0de5011a0000000000000000000000000000000000000000000beef));
    bytes32 private constant OTHER_ATA = bytes32(uint256(0xbad));

    DcaSpendGrantHook private hook;
    CctpAccount private account;
    MockToken private usdc;
    address private messenger = address(0xC0C7);
    address private swapVenue = address(0xBEEF);

    function setUp() public {
        DcaSpendGrantHook impl = new DcaSpendGrantHook();
        DcaHookProxy proxy =
            new DcaHookProxy(address(impl), abi.encodeCall(DcaSpendGrantHook.initialize, (address(this))));
        hook = DcaSpendGrantHook(payable(address(proxy)));
        account = new CctpAccount();
        usdc = new MockToken();

        hook.setCctpTokenMessenger(messenger);
        hook.setCctpMaxFee(5, 0); // 5 bps
        hook.setVenueAllowed(swapVenue, true);
        account.setGrant(hook, GRANT, _grant(MODE_CCTP_SOLANA, 0, 0));
        account.setSolanaMintRecipient(hook, ATA);
        VM.warp(1_800_000_000);
    }

    // ─────────────────────────── helpers ───────────────────────────

    function _grant(uint8 mode, uint64 window, uint256 windowBudget)
        private
        view
        returns (DcaSpendGrantHook.SpendGrant memory)
    {
        return DcaSpendGrantHook.SpendGrant({
            mode: mode,
            sourceToken: address(usdc),
            destToken: address(0),
            maxSpend: SPEND,
            cooldown: 0,
            window: window,
            windowBudget: windowBudget,
            validUntil: 0,
            enabled: true
        });
    }

    struct Burn {
        uint256 amount;
        uint32 domain;
        bytes32 recipient;
        address token;
        bytes32 caller;
        uint256 maxFee;
        uint32 finality;
    }

    function _good(uint256 amount) private view returns (Burn memory) {
        return Burn({
            amount: amount,
            domain: SOLANA,
            recipient: ATA,
            token: address(usdc),
            caller: bytes32(0),
            maxFee: (amount * 5) / 10000,
            finality: 1000
        });
    }

    function _burnCall(Burn memory b) private pure returns (bytes memory) {
        return abi.encodeWithSelector(
            DEPOSIT_FOR_BURN, b.amount, b.domain, b.recipient, b.token, b.caller, b.maxFee, b.finality
        );
    }

    function _batch(bytes32 grantId, uint256 approveAmount, address venue, bytes memory venueCall)
        private
        view
        returns (bytes memory)
    {
        Execution[] memory ex = new Execution[](3);
        ex[0] = Execution({target: address(hook), value: 0, callData: abi.encodeWithSelector(TAG_ROUTE, grantId)});
        ex[1] = Execution({target: address(usdc), value: 0, callData: abi.encodeWithSelector(APPROVE, venue, approveAmount)});
        ex[2] = Execution({target: venue, value: 0, callData: venueCall});
        return abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, ex);
    }

    function _burnBatch(Burn memory b) private view returns (bytes memory) {
        return _batch(GRANT, b.amount, messenger, _burnCall(b));
    }

    // ─────────────────────────── accepted ───────────────────────────

    function test_burnToTheRegisteredAccountPassesAndMeasuresTheSource() public {
        usdc.setBalance(address(account), 50_000_000);
        bytes memory hookData = account.pre(hook, _burnBatch(_good(SPEND)));
        require(hookData.length > 0, "source outflow is measured");
        usdc.setBalance(address(account), 40_000_000); // exactly the burn left
        account.post(hook, hookData);
    }

    function test_standardFinalityAndAFeeExactlyAtTheCapPass() public {
        Burn memory b = _good(SPEND);
        b.finality = 2000;
        b.maxFee = (SPEND * 5) / 10000;
        account.pre(hook, _burnBatch(b));
    }

    function test_aBurnBelowTheApprovalPasses() public {
        Burn memory b = _good(4_000_000);
        account.pre(hook, _batch(GRANT, SPEND, messenger, _burnCall(b)));
    }

    // ─────────────────────────── refused: the burn ───────────────────────────

    function test_refusesWhenNoRecipientIsRegistered() public {
        account.setSolanaMintRecipient(hook, bytes32(0));
        VM.expectRevert(DcaSpendGrantHook.CctpRecipientUnset.selector);
        account.pre(hook, _burnBatch(_good(SPEND)));
    }

    function test_refusesAnotherRecipient() public {
        Burn memory b = _good(SPEND);
        b.recipient = OTHER_ATA;
        VM.expectRevert(DcaSpendGrantHook.UnexpectedRecipient.selector);
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesAnotherDomain() public {
        Burn memory b = _good(SPEND);
        b.domain = 0; // Ethereum
        VM.expectRevert(DcaSpendGrantHook.CctpBadDestination.selector);
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesAnotherToken() public {
        Burn memory b = _good(SPEND);
        b.token = address(0xDEAD);
        VM.expectRevert(bytes4(keccak256("BadTarget()")));
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesBurningMoreThanApproved() public {
        Burn memory b = _good(SPEND);
        VM.expectRevert(bytes4(keccak256("BadApprovalAmount()")));
        account.pre(hook, _batch(GRANT, SPEND - 1, messenger, _burnCall(b)));
    }

    function test_refusesARestrictedDestinationCaller() public {
        Burn memory b = _good(SPEND);
        b.caller = bytes32(uint256(1));
        VM.expectRevert(DcaSpendGrantHook.CctpCallerNotOpen.selector);
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesAFeeOverTheCap() public {
        Burn memory b = _good(SPEND);
        b.maxFee = (SPEND * 5) / 10000 + 1;
        VM.expectRevert(DcaSpendGrantHook.CctpFeeTooHigh.selector);
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesAnUndefinedFinality() public {
        Burn memory b = _good(SPEND);
        b.finality = 500;
        VM.expectRevert(DcaSpendGrantHook.CctpBadFinality.selector);
        account.pre(hook, _burnBatch(b));
    }

    function test_refusesTheHookVariant() public {
        Burn memory b = _good(SPEND);
        bytes memory call = abi.encodeWithSelector(
            DEPOSIT_FOR_BURN_WITH_HOOK, b.amount, b.domain, b.recipient, b.token, b.caller, b.maxFee, b.finality, bytes("x")
        );
        VM.expectRevert(bytes4(keccak256("UnsupportedSelector()")));
        account.pre(hook, _batch(GRANT, SPEND, messenger, call));
    }

    function test_refusesTrailingCalldata() public {
        bytes memory call = abi.encodePacked(_burnCall(_good(SPEND)), uint256(0));
        VM.expectRevert(bytes4(keccak256("BadKernelCall()")));
        account.pre(hook, _batch(GRANT, SPEND, messenger, call));
    }

    function test_refusesAnOverspendCaughtAfterTheBatch() public {
        usdc.setBalance(address(account), 50_000_000);
        bytes memory hookData = account.pre(hook, _burnBatch(_good(SPEND)));
        usdc.setBalance(address(account), 30_000_000); // more left than the burn
        VM.expectRevert(DcaSpendGrantHook.SourceOverspent.selector);
        account.post(hook, hookData);
    }

    // ─────────────────────────── refused: the venue ───────────────────────────

    function test_refusesAnyOtherVenueEvenAnAllowedOne() public {
        VM.expectRevert(DcaSpendGrantHook.VenueNotAllowed.selector);
        account.pre(hook, _batch(GRANT, SPEND, swapVenue, _burnCall(_good(SPEND))));
    }

    function test_refusesEveryBurnWhileTheMessengerIsUnset() public {
        hook.setCctpTokenMessenger(address(0));
        VM.expectRevert(DcaSpendGrantHook.VenueNotAllowed.selector);
        account.pre(hook, _batch(GRANT, SPEND, address(0), _burnCall(_good(SPEND))));
    }

    /// The hole this mode must not open: swap mode never reads venue calldata, so a swap grant that
    /// could reach the TokenMessenger could burn to any recipient. Even if it were listed as a
    /// venue, it is refused outside MODE_CCTP_SOLANA.
    function test_aSwapGrantCannotReachTheMessengerEvenIfListed() public {
        hook.setVenueAllowed(messenger, true);
        bytes32 swapGrant = keccak256("swap");
        account.setGrant(hook, swapGrant, _grant(MODE_SWAP, 0, 0));
        Burn memory b = _good(SPEND);
        b.recipient = OTHER_ATA;
        VM.expectRevert(DcaSpendGrantHook.VenueNotAllowed.selector);
        account.pre(hook, _batch(swapGrant, SPEND, messenger, _burnCall(b)));
    }

    /// A session-key batch can call nothing on the hook but `tagRoute`, so it cannot re-point the
    /// recipient before burning.
    function test_aBatchCannotReRegisterTheRecipient() public {
        Execution[] memory ex = new Execution[](4);
        ex[0] = Execution({target: address(hook), value: 0, callData: abi.encodeWithSelector(TAG_ROUTE, GRANT)});
        ex[1] = Execution({
            target: address(hook),
            value: 0,
            callData: abi.encodeCall(DcaSpendGrantHook.setSolanaMintRecipient, (OTHER_ATA))
        });
        ex[2] = Execution({target: address(usdc), value: 0, callData: abi.encodeWithSelector(APPROVE, messenger, SPEND)});
        Burn memory b = _good(SPEND);
        b.recipient = OTHER_ATA;
        ex[3] = Execution({target: messenger, value: 0, callData: _burnCall(b)});
        VM.expectRevert(bytes4(keccak256("BadKernelCall()")));
        account.pre(hook, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, ex));
    }

    // ─────────────────────────── spend bounds and config ───────────────────────────

    function test_theWindowBudgetBoundsRepeatedBurns() public {
        bytes32 capped = keccak256("capped");
        account.setGrant(hook, capped, _grant(MODE_CCTP_SOLANA, 7 days, 15_000_000));
        account.pre(hook, _batch(capped, SPEND, messenger, _burnCall(_good(SPEND))));
        VM.expectRevert(bytes4(keccak256("BudgetExceeded()")));
        account.pre(hook, _batch(capped, SPEND, messenger, _burnCall(_good(SPEND))));
    }

    function test_setGrantAcceptsTheModeAndRefusesUnknownOnes() public {
        account.setGrant(hook, keccak256("ok"), _grant(MODE_CCTP_SOLANA, 0, 0));
        VM.expectRevert(DcaSpendGrantHook.BadMode.selector);
        account.setGrant(hook, keccak256("bad"), _grant(5, 0, 0));
    }

    function test_onlyTheOwnerSetsTheMessengerAndFeeCap() public {
        // An account (or anyone else) cannot point the mode at another contract or raise the fee.
        VM.expectRevert(bytes4(keccak256("NotOwner()")));
        account.setCctpTokenMessenger(hook, address(0xBAD));
        VM.expectRevert(bytes4(keccak256("NotOwner()")));
        account.setCctpMaxFee(hook, 10000, 0);
        hook.setCctpMaxFee(10, 1000);
        require(hook.cctpMaxFeeBps() == 10 && hook.cctpFlatFee() == 1000, "owner set the cap");
        VM.expectRevert(DcaSpendGrantHook.BadGrant.selector);
        hook.setCctpMaxFee(10001, 0);
    }

    function test_theRecipientIsPerAccount() public {
        CctpAccount second = new CctpAccount();
        require(hook.solanaMintRecipient(address(account)) == ATA, "first account registered");
        require(hook.solanaMintRecipient(address(second)) == bytes32(0), "second account did not");
    }
}
