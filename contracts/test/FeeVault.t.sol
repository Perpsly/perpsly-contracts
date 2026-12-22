// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {T} from "./Vm.sol";
import {Montra, IToken} from "../dryrun/Montra.sol";
import {Config, Market} from "../src/Types.sol";
import {PerpslyFactory} from "../src/PerpslyFactory.sol";
import {FeeVault, ILaunchHook} from "../src/FeeVault.sol";

contract MockArbSys {
    event Withdrawn(address to, uint256 amount);

    function withdrawEth(address to) external payable returns (uint256) {
        emit Withdrawn(to, msg.value);
        return 7;
    }
}

/// Runs against a fork of live Elysium: Montra's own contracts, untouched.
contract FeeVaultTest is T {
    PerpslyFactory f;
    address bot = address(0xB07);
    address creator = address(0xC4EA);
    address trader = address(0x74ADE);
    address stranger = address(0x5745);

    function setUp() public {
        vm.createSelectFork("https://rpc.montramarkets.xyz");
        f = new PerpslyFactory(
            address(new FeeVault(address(Montra.ROUTER), Montra.LENS)), address(0xDEAD1), address(this), bot
        );
        vm.etch(address(100), address(new MockArbSys()).code);
        vm.deal(trader, 1_000 ether);
    }

    function _cfg(address token, bool canLeave) internal view returns (Config memory c) {
        c.creator = creator;
        c.token = token;
        c.buybackBps = 500;
        c.creatorCanLeave = canLeave;
        c.markets = new Market[](1);
        c.markets[0] = Market(159, true, 5);
    }

    function _launch(bool canLeave) internal returns (FeeVault v, address token) {
        bytes32 salt = keccak256("t");
        token = Montra.TERMS.predictToken(creator, salt, 0);
        Config memory c = _cfg(token, canLeave);
        (address feeVault,) = f.addressesOf(c);
        vm.startPrank(creator);
        require(Montra.launch(salt, feeVault) == token, "predicted token");
        vm.stopPrank();
        // trading starts before the vault even exists: fees wait for its address
        _buy(token, 50 ether);
        vm.prank(stranger);
        require(f.deploy(c) == feeVault, "vault address");
        v = FeeVault(payable(feeVault));
    }

    function _buy(address token, uint256 a) internal returns (uint256 out) {
        vm.startPrank(trader);
        out = Montra.trade(token, true, a, trader);
        vm.stopPrank();
    }

    function test_new_token_fees_reach_the_contract() public {
        (FeeVault v, address token) = _launch(false);
        require(IToken(token).creator() == creator, "the creator stays the creator");
        vm.prank(stranger);
        uint256 got = v.collect();
        near(got, 0.3 ether, 1, "0.6% of 50 HYPE");
        near(v.tradePot(), got * 95 / 100, 1, "trade share");
        near(v.buybackPot(), got * 5 / 100, 1, "buyback share");
        eq(v.collect(), 0, "nothing twice");
    }

    function test_bridge_only_goes_to_own_trade_vault() public {
        (FeeVault v,) = _launch(false);
        v.collect();
        uint256 pot = v.tradePot();
        vm.recordLogs();
        vm.prank(stranger);
        eq(v.bridge(), pot, "amount");
        eq(v.tradePot(), 0, "emptied");
        eq(address(100).balance, pot, "went to the bridge");
        bytes memory d = vm.getRecordedLogs()[0].data;
        (address to,) = abi.decode(d, (address, uint256));
        require(to == v.peer(), "destination");
        vm.expectRevert(FeeVault.TooSmall.selector);
        v.bridge();
    }

    function test_existing_token_can_join() public {
        // launched earlier, paying the creator's own wallet
        vm.startPrank(creator);
        address token = Montra.launch(keccak256("old"), creator);
        vm.stopPrank();
        _buy(token, 20 ether);
        Config memory c = _cfg(token, false);
        FeeVault v = FeeVault(payable(f.deploy(c)));
        ILaunchHook hook = ILaunchHook(IToken(token).hook());
        bytes32 id = IToken(token).poolId();
        vm.prank(creator);
        hook.updateRecipient(id, address(v));
        near(v.collect(), 0.12 ether, 1, "unclaimed fees move too");
        // and the creator cannot quietly take it back
        vm.prank(creator);
        vm.expectRevert();
        hook.updateRecipient(id, creator);
    }

    function test_buyback_burns() public {
        (FeeVault v, address token) = _launch(false);
        v.collect();
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(v).call{value: 1 ether}(""); // profit coming home
        require(ok);
        uint256 pot = v.tradePot();
        v.mark();
        vm.warp(block.timestamp + 6 minutes);
        uint256 supply = IToken(token).totalSupply();
        vm.prank(bot, bot);
        uint256 out = v.buyback(1 ether);
        require(out > 0, "bought");
        eq(IToken(token).totalSupply(), supply - out, "supply fell");
        eq(IToken(token).balanceOf(address(v)), 0, "keeps none");
        eq(v.tradePot(), pot, "trading money untouched");
    }

    function test_buyback_refuses() public {
        (FeeVault v, address token) = _launch(false);
        v.collect();
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(v).call{value: 2 ether}("");
        require(ok);
        vm.prank(stranger, stranger);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.buyback(1 ether);
        // bot through a contract, where the price could be moved in the same transaction
        vm.prank(bot, stranger);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.buyback(1 ether);
        // no reading, or one too fresh
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.TooEarly.selector);
        v.buyback(1 ether);
        v.mark();
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.TooEarly.selector);
        v.buyback(1 ether);
        // more than the buyback money
        vm.warp(block.timestamp + 6 minutes);
        uint256 tooMuch = v.buybackPot() + 1;
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.TooSmall.selector);
        v.buyback(uint128(tooMuch));
        // pumped since the reading
        _buy(token, 100 ether);
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.PriceMoved.selector);
        v.buyback(1 ether);
        // paused
        f.setPaused(true);
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.buyback(1 ether);
    }

    function test_refreshing_the_price_cannot_block_buybacks() public {
        (FeeVault v,) = _launch(false);
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(v).call{value: 2 ether}("");
        require(ok);
        v.mark();
        vm.warp(block.timestamp + 5 minutes);
        vm.prank(stranger);
        v.mark(); // a griefer refreshes it at the first chance
        vm.prank(bot, bot);
        v.buyback(1 ether);
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.TooEarly.selector);
        v.buyback(0.1 ether); // one buyback per five minutes
        vm.warp(block.timestamp + 2 hours);
        vm.prank(bot, bot);
        vm.expectRevert(FeeVault.TooEarly.selector);
        v.buyback(0.1 ether); // readings expire
    }

    function test_leave() public {
        (FeeVault v, address token) = _launch(true);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.requestLeave();
        vm.startPrank(creator);
        v.requestLeave();
        vm.expectRevert(FeeVault.TooEarly.selector);
        v.leave();
        vm.warp(block.timestamp + 7 days);
        v.leave();
        vm.stopPrank();
        require(ILaunchHook(IToken(token).hook()).recipientOf(IToken(token).poolId()) == creator, "recipient");
        require(v.tradePot() > 0, "earned fees stayed");
    }

    function test_no_leave_without_the_right() public {
        (FeeVault v,) = _launch(false);
        vm.prank(creator);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.requestLeave();
    }

    function test_no_second_init() public {
        (FeeVault v, address token) = _launch(false);
        Config memory c = _cfg(token, true);
        vm.expectRevert(FeeVault.NotAllowed.selector);
        v.init(c, stranger);
        FeeVault impl = FeeVault(payable(f.feeVaultImpl()));
        vm.expectRevert(FeeVault.NotAllowed.selector);
        impl.init(c, stranger);
        vm.expectRevert(PerpslyFactory.AlreadyDeployed.selector);
        f.deploy(_cfg(token, false));
    }
}
