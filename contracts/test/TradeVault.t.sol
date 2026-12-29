// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {T, Vm} from "./Vm.sol";
import {Config, Market, Strategy} from "../src/Types.sol";
import {Core} from "../src/Core.sol";
import {PerpslyFactory} from "../src/PerpslyFactory.sol";
import {TradeVault} from "../src/TradeVault.sol";

/// Fork of live HyperEVM: real CoreWriter, HYPE system address and Elysium inbox.
/// A local fork cannot run HyperCore's precompiles, so their answers are set by hand here;
/// dryrun/ checks the same reads against a live node.
contract TradeVaultTest is T {
    address constant INBOX = 0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff;
    address constant WRITER = 0x3333333333333333333333333333333333333333;
    PerpslyFactory f;
    TradeVault v;
    address bot = address(0xB07);
    address agent = address(0xA6E);
    address stranger = address(0x5745);
    uint64 constant HYPE_PX = 66e8;
    uint64 constant NVDA_PX = 134e8;

    function setUp() public {
        vm.createSelectFork("https://rpc.hyperliquid.xyz/evm");
        f = new PerpslyFactory(
            address(0xDEAD1), address(new TradeVault(INBOX)), address(this), bot, address(0x9E), address(0)
        );
        _market(159, "HYPE", 2, 10, 660_000);
        _market(10_002, "xyz:NVDA", 3, 10, 134_000);
        Config memory c;
        c.creator = address(0xC4EA);
        c.token = address(0x7);
        c.markets = new Market[](2);
        c.strategy = Strategy(20, 20, 25, 4, 1);
        c.markets[0] = Market(159, true, 5, 60);
        c.markets[1] = Market(10_002, false, 3, 40);
        v = TradeVault(payable(f.deploy(c)));
        _pos(159, 0, 5, false);
        _pos(10_002, 0, 3, false);
        _bal(0, 0);
        _bal(150, 0);
        _exists(false);
    }

    function _market(uint32 p, string memory n, uint8 d, uint8 lev, uint64 px) internal {
        vm.mockCall(address(0x80a), abi.encode(p), abi.encode(Core.PerpInfo(n, 1, d, lev, false)));
        vm.mockCall(address(0x807), abi.encode(p), abi.encode(px));
    }

    function _pos(uint32 p, int64 szi, uint32 lev, bool iso) internal {
        vm.mockCall(address(0x813), abi.encode(address(v), p), abi.encode(szi, uint64(0), int64(0), lev, iso));
    }

    function _bal(uint64 token, uint64 amount) internal {
        vm.mockCall(address(0x801), abi.encode(address(v), token), abi.encode(amount, uint64(0), uint64(0)));
    }

    function _exists(bool e) internal {
        vm.mockCall(address(0x810), abi.encode(address(v)), abi.encode(e));
    }

    function _live() internal {
        _exists(true);
        vm.startPrank(bot);
        v.startSetup(agent);
        _pos(159, 0, 5, true);
        _pos(10_002, 0, 3, true);
        v.finishSetup();
        vm.stopPrank();
        vm.warp(block.timestamp + 11 minutes);
        _bal(0, 1_000e8);
    }

    function _action(uint256 i) internal returns (address user, bytes memory a) {
        Vm.Log[] memory l = vm.getRecordedLogs();
        uint256 n;
        for (uint256 k; k < l.length; k++) {
            if (l[k].emitter == WRITER) {
                if (n++ == i) return (address(uint160(uint256(l[k].topics[1]))), abi.decode(l[k].data, (bytes)));
            }
        }
        revert("no action");
    }

    function test_setup_is_checked_by_the_contract() public {
        vm.startPrank(bot);
        vm.expectRevert(TradeVault.NotActivated.selector);
        v.startSetup(agent);
        _exists(true);
        _bal(0, 11e8); // a stranger's gift must not block setup
        vm.deal(address(v), 1 ether);
        v.startSetup(agent);
        vm.expectRevert(TradeVault.WrongStage.selector);
        v.toCore(1); // and no fee money moves while a key can sign
        vm.expectRevert(abi.encodeWithSelector(TradeVault.NotIsolated.selector, uint32(159)));
        v.finishSetup();
        _pos(159, 0, 5, true);
        _pos(10_002, 0, 4, true); // isolated, wrong leverage
        vm.expectRevert(abi.encodeWithSelector(TradeVault.NotIsolated.selector, uint32(10_002)));
        v.finishSetup();
        _pos(10_002, 0, 3, true);
        v.finishSetup();
        // nothing moves until the key had time to be dropped
        vm.expectRevert(TradeVault.WrongStage.selector);
        v.toCore(1);
        vm.expectRevert(TradeVault.WrongStage.selector);
        v.open(0, HYPE_PX, 1e8);
        vm.expectRevert(TradeVault.WrongStage.selector);
        v.startSetup(agent); // no way back to a signing key
        vm.stopPrank();
    }

    function test_order_bytes() public {
        _live();
        vm.recordLogs();
        vm.prank(bot);
        v.open(1, NVDA_PX, 2e8);
        (address user, bytes memory a) = _action(0);
        require(user == address(v), "the vault is the account");
        // xyz:NVDA is 110002 in orders, sold because the token is short, IOC
        require(
            keccak256(a)
                == keccak256(
                    abi.encodePacked(
                        hex"01000001",
                        abi.encode(uint32(110_002), false, NVDA_PX, uint64(2e8), false, uint8(3), uint128(0))
                    )
                ),
            "encoding"
        );
    }

    function _orderBytes(uint32 asset, bool isBuy, uint64 px, uint64 sz, bool reduceOnly)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(hex"01000001", abi.encode(asset, isBuy, px, sz, reduceOnly, uint8(3), uint128(0)))
        );
    }

    /// Whoever closes, and whatever the state, the order is on the other side and reduce-only.
    function test_closing_can_never_flip_a_position() public {
        _live();
        vm.recordLogs();
        vm.startPrank(bot);
        v.close(0, HYPE_PX, 1e8); // long: sold
        v.close(1, NVDA_PX, 2e8); // short: bought back
        vm.stopPrank();
        f.setPaused(true);
        vm.prank(bot);
        v.close(0, HYPE_PX, 1e8);
        vm.warp(block.timestamp + 14 days);
        vm.prank(stranger);
        v.close(1, NVDA_PX, 2e8);
        Vm.Log[] memory l = vm.getRecordedLogs();
        bytes32 sell = _orderBytes(159, false, HYPE_PX, 1e8, true);
        bytes32 buy = _orderBytes(110_002, true, NVDA_PX, 2e8, true);
        bytes32[4] memory want = [sell, buy, sell, buy];
        uint256 n;
        for (uint256 i; i < l.length; i++) {
            if (l[i].emitter != WRITER) continue;
            require(keccak256(abi.decode(l[i].data, (bytes))) == want[n++], "close order");
        }
        eq(n, 4, "orders");
    }

    /// The other actions that touch money or keys, byte for byte.
    function test_conversion_and_return_bytes() public {
        _live();
        vm.recordLogs();
        vm.startPrank(bot);
        v.convert(true, HYPE_PX, 1e8);
        v.convert(false, HYPE_PX, 2e8);
        v.homeFromCore(3e8);
        vm.stopPrank();
        Vm.Log[] memory l = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < l.length; i++) {
            if (l[i].emitter != WRITER) continue;
            bytes32 got = keccak256(abi.decode(l[i].data, (bytes)));
            if (n == 0) require(got == _orderBytes(10_107, false, HYPE_PX, 1e8, false), "HYPE sold");
            if (n == 1) require(got == _orderBytes(10_107, true, HYPE_PX, 2e8, false), "HYPE bought");
            if (n == 2) {
                // to the system address, which credits this same contract on HyperEVM, and nowhere else
                address system = 0x2222222222222222222222222222222222222222;
                bytes memory want = abi.encodePacked(hex"01000006", abi.encode(system, uint64(150), uint64(3e8)));
                require(got == keccak256(want), "HYPE home");
            }
            n++;
        }
        eq(n, 3, "actions");
        // conversions are held to the oracle and to the day's volume like any trade
        vm.startPrank(bot);
        vm.expectRevert(TradeVault.BadPrice.selector);
        v.convert(true, 65e8, 1e8);
        vm.expectRevert(TradeVault.BadPrice.selector);
        v.convert(false, 67e8, 1e8);
        vm.expectRevert(TradeVault.DayLimit.selector);
        v.convert(true, HYPE_PX, 230e8);
        vm.stopPrank();
        f.setPaused(true);
        vm.startPrank(bot);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.convert(true, HYPE_PX, 1e8);
        v.convert(false, HYPE_PX, 1e8);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.toCore(1);
        vm.stopPrank();
    }

    function test_setup_key_is_replaced() public {
        _exists(true);
        _pos(159, 0, 5, true);
        _pos(10_002, 0, 3, true);
        vm.startPrank(bot);
        v.startSetup(agent);
        vm.recordLogs();
        v.finishSetup();
        vm.stopPrank();
        (, bytes memory a) = _action(0);
        bytes32 keep = keccak256(abi.encodePacked(hex"01000009", abi.encode(agent, "")));
        require(a.length == abi.encodePacked(hex"01000009", abi.encode(agent, "")).length, "an agent action");
        require(keccak256(a) != keep, "not the same key");
        vm.recordLogs();
        vm.prank(stranger);
        v.revokeAgent();
        (address user,) = _action(0);
        require(user == address(v), "anyone can repeat it for the vault");
    }

    function test_bot_cannot_trade_badly() public {
        _live();
        vm.startPrank(bot);
        vm.expectRevert(TradeVault.BadPrice.selector);
        v.open(0, 67e8, 1e8); // buying 1.5% over the oracle
        vm.expectRevert(TradeVault.BadPrice.selector);
        v.open(1, 132e8, 1e8); // selling 1.5% under it
        vm.expectRevert(TradeVault.BadPrice.selector);
        v.close(0, 65e8, 1e8);
        // a day's volume: 3 x (1000 dollars x 5) = 15000 dollars, about 227 HYPE
        v.open(0, HYPE_PX, 200e8);
        vm.expectRevert(TradeVault.DayLimit.selector);
        v.open(0, HYPE_PX, 30e8);
        vm.warp(block.timestamp + 1 days);
        v.open(0, HYPE_PX, 30e8);
        // leverage changed behind the contract's back
        _pos(159, 0, 10, true);
        vm.expectRevert(abi.encodeWithSelector(TradeVault.NotIsolated.selector, uint32(159)));
        v.open(0, HYPE_PX, 1e8);
        vm.stopPrank();
    }

    function test_strangers_and_pause() public {
        _live();
        vm.deal(address(v), 5 ether);
        vm.startPrank(stranger);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.open(0, HYPE_PX, 1e8);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.close(0, HYPE_PX, 1e8);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.toCore(1 ether);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.homeFromCore(1);
        vm.stopPrank();
        f.setPaused(true);
        vm.startPrank(bot);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.open(0, HYPE_PX, 1e8);
        v.close(0, HYPE_PX, 1e8); // getting out still works
        v.homeFromCore(1e8);
        vm.stopPrank();
    }

    function test_money_is_not_stuck_without_the_bot() public {
        _live();
        vm.deal(address(v), 5 ether);
        vm.warp(block.timestamp + 14 days);
        vm.startPrank(stranger);
        v.close(0, HYPE_PX, 1e8);
        v.convert(false, HYPE_PX, 1e8);
        v.homeFromCore(1e8);
        v.homeToElysium(5 ether, 2 gwei);
        vm.expectRevert(TradeVault.NotAllowed.selector);
        v.open(0, HYPE_PX, 1e8);
        vm.stopPrank();
    }

    function test_hype_goes_to_core_and_home() public {
        _live();
        vm.deal(address(v), 5 ether);
        uint256 sys = 0x2222222222222222222222222222222222222222.balance;
        vm.prank(bot);
        v.toCore(2 ether);
        eq(0x2222222222222222222222222222222222222222.balance - sys, 2 ether, "to the HyperCore account");
        vm.recordLogs();
        vm.prank(bot);
        v.homeToElysium(3 ether, 2 gwei);
        eq(address(v).balance, 0, "sent");
        // the real inbox's message carries the FeeVault as destination
        Vm.Log[] memory l = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < l.length; i++) {
            if (l[i].emitter != INBOX) continue;
            (bytes memory m) = abi.decode(l[i].data, (bytes));
            (uint256 to, uint256 value) = abi.decode(m, (uint256, uint256));
            require(address(uint160(to)) == v.peer(), "destination");
            near(value, 3 ether, 10, "value");
            found = true;
        }
        require(found, "inbox message");
    }

    function test_no_burner_here() public view {
        require(f.burner() == address(0), "the burner lives on Elysium only");
    }

    /// Hyperliquid may lower a market's limit, or drop the market, after a creator chose it. The vault
    /// must still deploy, or HYPE already bridged to its address could never leave.
    function test_market_below_our_leverage_blocks_setup_not_the_money() public {
        Config memory c;
        c.creator = address(0xC4EA);
        c.token = address(0x8);
        c.markets = new Market[](1);
        c.strategy = Strategy(20, 20, 25, 4, 1);
        c.markets[0] = Market(159, true, 5, 100);
        (, address at) = f.addressesOf(c);
        vm.deal(at, 3 ether); // arrived before the vault was deployed
        _market(159, "HYPE", 2, 3, 660_000);
        v = TradeVault(payable(f.deploy(c)));
        _exists(true);
        vm.prank(bot);
        vm.expectRevert(TradeVault.BadMarket.selector);
        v.startSetup(agent);
        vm.prank(bot);
        v.homeToElysium(3 ether, 2 gwei);
        eq(address(v).balance, 0, "all of it went home");
    }
}
