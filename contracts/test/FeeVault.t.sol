// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {T, Vm} from "./Vm.sol";
import {Montra, IToken} from "../dryrun/Montra.sol";
import {Config, Market, Strategy} from "../src/Types.sol";
import {PerpslyFactory} from "../src/PerpslyFactory.sol";
import {Buyback, ILaunchHook} from "../src/Buyback.sol";
import {FeeVault} from "../src/FeeVault.sol";
import {RelayRoute, RelayOrder} from "../src/RelayRoute.sol";
import {PerpslyBurner} from "../src/PerpslyBurner.sol";

contract MockArbSys {
    event Withdrawn(address to, uint256 amount);

    function withdrawEth(address to) external payable returns (uint256) {
        emit Withdrawn(to, msg.value);
        return 7;
    }
}

contract Refuser {}

/// Runs against a fork of live Elysium: Montra's own contracts, untouched.
contract FeeVaultTest is T {
    PerpslyFactory f;
    address bot = address(0xB07);
    address creator = address(0xC4EA);
    address trader = address(0x74ADE);
    address stranger = address(0x5745);
    address team = address(0x7EA);
    address perpsly; // where PERPSLY will launch
    PerpslyBurner burner;
    RelayRoute route;

    function setUp() public {
        vm.createSelectFork("https://rpc.montramarkets.xyz");
        perpsly = Montra.TERMS.predictToken(team, keccak256("perpsly"), 0);
        route = new RelayRoute(
            0x4cD00E387622C35bDDB9b4c962C136462338BC31,
            0xD329b88BA62483918c3F6c9421178345cF9EEBc2,
            0xf70da97812CB96acDF810712Aa562db8dfA3dbEF,
            0x0729E2a4716d9f7dD17858d5d504426D228697f7
        );
        f = new PerpslyFactory(
            address(new FeeVault(address(Montra.ROUTER), Montra.LENS)),
            address(0xDEAD1),
            address(this),
            bot,
            perpsly,
            address(route)
        );
        burner = PerpslyBurner(payable(f.burner()));
        vm.etch(address(100), address(new MockArbSys()).code);
        vm.deal(trader, 1_000 ether);
    }

    function _cfg(address token, uint16 creatorBps) internal view returns (Config memory c) {
        c.creator = creator;
        c.token = token;
        c.creatorBps = creatorBps;
        c.markets = new Market[](1);
        c.markets[0] = Market(159, true, 5, 100);
        c.strategy = Strategy(20, 20, 25, 4, 1);
    }

    function _launch(uint16 creatorBps) internal returns (FeeVault v, address token) {
        bytes32 salt = keccak256("t");
        token = Montra.TERMS.predictToken(creator, salt, 0);
        Config memory c = _cfg(token, creatorBps);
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
        (FeeVault v, address token) = _launch(0);
        require(IToken(token).creator() == creator, "the creator stays the creator");
        // nobody can push fees in past the split, which would turn them all into buyback money
        ILaunchHook hook = ILaunchHook(IToken(token).hook());
        bytes32 id = IToken(token).poolId();
        vm.prank(stranger);
        vm.expectRevert();
        hook.claim(id, address(v));
        vm.prank(stranger);
        uint256 got = v.collect();
        near(got, 0.3 ether, 1, "0.6% of 50 HYPE");
        near(address(burner).balance, got / 10, 1, "PERPSLY share");
        near(v.tradePot(), got * 90 / 100, 1, "everything else trades");
        eq(v.buybackPot(), 0, "only money from the positions buys back");
        eq(v.collect(), 0, "nothing twice");
    }

    function test_bridge_only_goes_to_own_trade_vault() public {
        (FeeVault v,) = _launch(0);
        v.collect();
        uint256 pot = v.tradePot();
        // a stranger must not be able to push the money onto the slow road
        vm.prank(stranger);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.bridge();
        vm.warp(block.timestamp + 2 days);
        vm.recordLogs();
        vm.prank(stranger);
        eq(v.bridge(), pot, "amount");
        eq(v.tradePot(), 0, "emptied");
        eq(address(100).balance, pot, "went to the bridge");
        bytes memory d = vm.getRecordedLogs()[0].data;
        (address to,) = abi.decode(d, (address, uint256));
        require(to == v.peer(), "destination");
        vm.prank(bot);
        vm.expectRevert(Buyback.TooSmall.selector);
        v.bridge();
    }

    function _order(uint256 salt, uint256 amount) internal view returns (RelayOrder memory) {
        return RelayOrder(salt, amount, amount * 98, amount * 100, uint32(block.timestamp + 7 days));
    }

    function test_relay_pays_only_the_own_account() public {
        (FeeVault v,) = _launch(1_500);
        v.collect();
        uint256 pot = v.tradePot();
        uint256 buy = v.buybackPot();
        uint256 owed = v.creatorPot();
        RelayOrder memory o = _order(1, 6e6);
        vm.prank(stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.relay(o);
        f.setPaused(true);
        vm.prank(bot);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.relay(o);
        f.setPaused(false);

        bytes32 want = route.orderId(address(v), v.peer(), o);
        vm.prank(bot);
        require(v.relay(o) == want, "the order names this token's account and refunds this vault");
        uint256 left = v.tradePot();
        near(pot - left, 6e6 * route.averagePrice() / 1e18, 200, "spent about 6 dollars of HYPE");
        eq(v.buybackPot(), buy, "buyback money untouched");
        eq(v.creatorPot(), owed, "creator untouched");
        eq(address(v).balance, left + buy + owed, "nothing lost");

        // more than the trading money can buy, though the vault holds more in the other pots
        o = _order(2, 1_000e6);
        vm.prank(bot);
        vm.expectRevert();
        v.relay(o);
        _silence();
        o = _order(3, 1e6);
        vm.prank(bot);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.relay(o);
    }

    function test_refunds_are_sent_again() public {
        (FeeVault v,) = _launch(0);
        v.collect();
        vm.startPrank(address(route.depository()));
        route.usdc().transfer(address(v), 6e6);
        vm.stopPrank();
        uint256 pot = v.tradePot();
        RelayOrder memory o = _order(1, 6e6);
        vm.prank(bot);
        v.relay(o);
        eq(v.tradePot(), pot, "no HYPE spent");
        eq(route.usdc().balanceOf(address(v)), 0, "sent");
    }

    function test_route_changes_take_three_days() public {
        (FeeVault v,) = _launch(0);
        v.collect();
        vm.prank(stranger);
        vm.expectRevert(PerpslyFactory.NotOwner.selector);
        f.proposeRoute(stranger);
        vm.expectRevert(PerpslyFactory.TooEarly.selector);
        f.applyRoute();
        f.proposeRoute(address(0));
        vm.warp(block.timestamp + 3 days - 1);
        vm.expectRevert(PerpslyFactory.TooEarly.selector);
        f.applyRoute();
        vm.warp(block.timestamp + 1);
        f.applyRoute();
        vm.expectRevert(PerpslyFactory.TooEarly.selector);
        f.applyRoute(); // one proposal, one change
        RelayOrder memory o = _order(1, 6e6);
        vm.prank(bot);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.relay(o);
        vm.prank(bot);
        require(v.bridge() > 0, "the official bridge still works");
    }

    function test_existing_token_can_join() public {
        // launched earlier, paying the creator's own wallet
        vm.startPrank(creator);
        address token = Montra.launch(keccak256("old"), creator);
        vm.stopPrank();
        _buy(token, 20 ether);
        Config memory c = _cfg(token, 0);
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
        (FeeVault v, address token) = _launch(0);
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
        (FeeVault v, address token) = _launch(0);
        v.collect();
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(v).call{value: 2 ether}("");
        require(ok);
        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.buyback(1 ether);
        // bot through a contract, where the price could be moved in the same transaction
        vm.prank(bot, stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.buyback(1 ether);
        // no reading, or one too fresh
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.buyback(1 ether);
        v.mark();
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.buyback(1 ether);
        // more than the buyback money
        vm.warp(block.timestamp + 6 minutes);
        uint256 tooMuch = v.buybackPot() + 1;
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooSmall.selector);
        v.buyback(uint128(tooMuch));
        // pumped since the reading
        _buy(token, 100 ether);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.PriceMoved.selector);
        v.buyback(1 ether);
        // paused
        f.setPaused(true);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.buyback(1 ether);
    }

    function test_refreshing_the_price_cannot_block_buybacks() public {
        (FeeVault v,) = _launch(0);
        vm.deal(address(this), 10 ether);
        (bool ok,) = address(v).call{value: 8 ether}("");
        require(ok);
        v.mark();
        vm.warp(block.timestamp + 5 minutes);
        vm.prank(stranger);
        v.mark(); // a griefer refreshes it at the first chance
        vm.prank(bot, bot);
        v.buyback(1 ether);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.buyback(0.1 ether); // one buyback per five minutes
        vm.warp(block.timestamp + 2 hours);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.buyback(0.1 ether); // readings expire
    }

    function _fund(address to, uint256 a) internal {
        vm.deal(address(this), a);
        (bool ok,) = to.call{value: a}("");
        require(ok, "fund");
    }

    function _silence() internal {
        vm.warp(f.lastBeat() + f.SILENCE());
        require(f.silent(), "silent");
    }

    function test_creator_share() public {
        (FeeVault v,) = _launch(1_500);
        uint256 got = v.collect();
        near(address(burner).balance, got * 10 / 100, 1, "PERPSLY 10%");
        near(v.creatorPot(), got * 15 / 100, 1, "creator 15%");
        near(v.tradePot(), got * 75 / 100, 1, "the rest trades");
        eq(v.buybackPot(), 0, "no fee buys back");
        eq(
            address(burner).balance + v.creatorPot() + v.tradePot() + v.buybackPot(),
            got,
            "every wei has exactly one owner"
        );
        // money coming home is not charged when it arrives
        uint256 pot = v.buybackPot();
        uint256 owed = v.creatorPot();
        _fund(address(v), 1 ether);
        eq(v.buybackPot(), pot + 1 ether, "it is for buybacks");
        eq(v.creatorPot(), owed, "until the bot reports a profit");

        vm.prank(stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.claimCreator(stranger);
        address refuser = address(new Refuser());
        vm.prank(creator);
        vm.expectRevert();
        v.claimCreator(refuser);
        eq(v.creatorPot(), owed, "a failed payout loses nothing");
        v.collect(); // and does not hold up fees
        address wallet = address(0xCA54);
        vm.prank(creator);
        eq(v.claimCreator(wallet), owed, "paid");
        eq(wallet.balance, owed, "to the address the creator chose");
        eq(v.buybackPot(), pot + 1 ether, "nothing else moved");
        vm.prank(creator);
        vm.expectRevert(Buyback.TooSmall.selector);
        v.claimCreator(wallet);
    }

    function test_creator_can_keep_all_that_is_left() public {
        (FeeVault v,) = _launch(9_000);
        uint256 got = v.collect();
        eq(v.creatorPot(), got * 9_000 / 10_000, "the creator's nine tenths");
        eq(address(burner).balance, got / 10, "PERPSLY");
        require(v.tradePot() <= 1, "nothing but dust trades");
    }

    function test_creator_earns_a_fifth_of_profit() public {
        (FeeVault v,) = _launch(0);
        v.collect();
        eq(v.rewardLeft(), 0, "fees are not profit");
        _fund(address(v), 10 ether);
        eq(v.rewardLeft(), 2 ether, "a fifth of what came home");
        vm.prank(stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.rewardCreator(1);
        vm.prank(creator);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.rewardCreator(1);
        vm.startPrank(bot);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.rewardCreator(2 ether + 1);
        vm.expectRevert(Buyback.TooSmall.selector);
        v.rewardCreator(0);
        v.rewardCreator(0.5 ether); // most of it was margin
        vm.stopPrank();
        eq(v.creatorPot(), 0.5 ether, "kept for the creator");
        eq(v.buybackPot(), 9.5 ether, "the rest buys back");
        eq(v.rewardLeft(), 1.5 ether, "what is left of the fifth");

        // buying back changes nothing about the limit
        v.mark();
        vm.warp(v.markAt() + 6 minutes);
        vm.prank(bot, bot);
        v.buyback(1 ether);
        eq(v.spent(), 1 ether, "spent");
        eq(v.rewardLeft(), 1.5 ether, "still the same fifth");
        vm.prank(bot);
        v.rewardCreator(1.5 ether);
        vm.prank(bot);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.rewardCreator(1);
        vm.prank(creator);
        eq(v.claimCreator(creator), 2 ether, "paid out");
        eq(v.rewardLeft(), 0, "a payout does not renew it");

        f.setPaused(true);
        _fund(address(v), 1 ether);
        vm.prank(bot);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.rewardCreator(0.1 ether);
    }

    /// Fees that never traded join the buybacks during silence. They are no profit when the bot returns.
    function test_swept_fees_are_not_profit() public {
        (FeeVault v,) = _launch(0);
        v.collect();
        _silence();
        v.mark();
        vm.warp(v.markAt() + 6 minutes);
        vm.prank(stranger, stranger);
        v.buyback(0.1 ether);
        eq(v.tradePot(), 0, "swept");
        vm.prank(bot);
        f.beat();
        eq(v.rewardLeft(), 0, "no profit");
        _fund(address(v), 1 ether);
        eq(v.rewardLeft(), 0.2 ether, "only from what came home");
    }

    function test_buyback_cannot_spend_the_creators_or_trading_money() public {
        (FeeVault v,) = _launch(3_000);
        v.collect();
        _fund(address(v), 0.5 ether);
        uint256 pot = v.buybackPot();
        v.mark();
        vm.warp(block.timestamp + 6 minutes);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooSmall.selector);
        v.buyback(uint128(pot + 1));
        vm.prank(bot, bot);
        v.buyback(uint128(pot));
        eq(address(v).balance, v.tradePot() + v.creatorPot(), "only the buyback money went");
    }

    function test_perpsly_buys_itself_back() public {
        // money arrives before PERPSLY even exists, and waits
        (FeeVault other,) = _launch(1_500);
        other.collect();
        uint256 waiting = address(burner).balance;
        require(waiting > 0, "waiting");
        vm.expectRevert();
        burner.mark();

        // PERPSLY launches as a token with a vault, the team being its creator
        Config memory c = _cfg(perpsly, 3_000);
        c.creator = team;
        (address feeVault,) = f.addressesOf(c);
        vm.startPrank(team);
        require(Montra.launch(keccak256("perpsly"), feeVault) == perpsly, "address known in advance");
        vm.stopPrank();
        require(address(burner.token()) == perpsly, "burner token");
        _buy(perpsly, 50 ether);
        uint256 got = FeeVault(payable(f.deploy(c))).collect();
        near(address(burner).balance - waiting, got / 10, 1, "PERPSLY pays its own tenth");

        burner.mark();
        vm.warp(block.timestamp + 6 minutes);
        uint256 supply = IToken(perpsly).totalSupply();
        uint256 pot = burner.buybackPot();
        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        burner.buyback(uint128(pot));
        vm.prank(bot, bot);
        uint256 out = burner.buyback(uint128(pot));
        eq(IToken(perpsly).totalSupply(), supply - out, "burned");
        eq(burner.burned(), out, "counted");
        eq(address(burner).balance, 0, "all spent");
        eq(IToken(perpsly).balanceOf(address(burner)), 0, "keeps none");
    }

    function test_heartbeat() public {
        vm.prank(stranger);
        vm.expectRevert(PerpslyFactory.NotOperator.selector);
        f.beat();
        vm.warp(f.lastBeat() + 30 days - 1);
        require(!f.silent(), "not yet");
        vm.prank(bot);
        f.beat();
        vm.warp(block.timestamp + 30 days - 1);
        require(!f.silent(), "the beat restarted the clock");
        vm.warp(block.timestamp + 1);
        require(f.silent(), "silent");
        vm.prank(bot);
        f.beat();
        require(!f.silent(), "back");
    }

    function test_creator_takes_the_stream_back_only_when_silent() public {
        (FeeVault v, address token) = _launch(1_500);
        vm.prank(creator);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.reclaimStream();
        _silence();
        vm.prank(stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.reclaimStream();
        vm.prank(creator);
        v.reclaimStream();
        require(ILaunchHook(IToken(token).hook()).recipientOf(IToken(token).poolId()) == creator, "recipient");
        require(v.tradePot() > 0 && v.creatorPot() > 0, "earlier fees were split as always");
        uint256 held = address(v).balance;
        _buy(token, 10 ether);
        (bool ok,) = address(v).call(abi.encodeCall(v.collect, ()));
        ok; // whether Montra reverts or pays nothing, no new fee may arrive here
        eq(address(v).balance, held, "new fees are the creator's");
    }

    function test_anyone_buys_back_once_silent() public {
        (FeeVault v, address token) = _launch(1_500);
        v.collect();
        _fund(address(v), 1 ether);
        f.setPaused(true); // a pause nobody is left to lift
        _silence();
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.bridge(); // nobody would trade it on the other side
        v.mark();
        vm.warp(block.timestamp + 6 minutes);

        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.buyback(0.25 ether + 1);
        uint256 owed = v.creatorPot();
        uint256 supply = IToken(token).totalSupply();
        vm.prank(stranger, stranger);
        uint256 out = v.buyback(0.25 ether);
        eq(IToken(token).totalSupply(), supply - out, "burned");
        eq(v.tradePot(), 0, "trading money joined the buybacks");
        eq(v.creatorPot(), owed, "the creator's share did not");
        eq(v.buybackPot(), address(v).balance - owed, "pot");

        vm.warp(block.timestamp + 30 minutes);
        v.mark();
        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.TooEarly.selector);
        v.buyback(0.1 ether);
        vm.warp(block.timestamp + 31 minutes);
        vm.prank(stranger, stranger);
        v.buyback(0.1 ether);

        // the bot returns: strangers lose the right again
        vm.prank(bot);
        f.beat();
        vm.warp(block.timestamp + 20 minutes);
        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.buyback(0.1 ether);
    }

    function test_daily_budget() public {
        (FeeVault v,) = _launch(0);
        _fund(address(v), 40 ether);
        eq(v.budgetLeft(), 10 ether, "a quarter of the pot");
        v.mark();
        vm.warp((v.markAt() / 1 days + 1) * 1 days);
        v.mark();
        vm.warp(v.markAt() + 6 minutes);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.buyback(10 ether + 1);
        vm.prank(bot, bot);
        v.buyback(2 ether);
        eq(v.budgetLeft(), 8 ether, "spending does not shrink the day's budget");
        vm.deal(address(v), address(v).balance + 4 ether);
        eq(v.budgetLeft(), 9 ether, "new money adds its quarter");
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        eq(v.budgetLeft(), 42 ether / 4, "a new day");
        vm.deal(address(v), 0.5 ether);
        eq(v.budgetLeft(), 1 ether, "small pots are not held up");
    }

    /// With the bot's key: pump the pool, note that price, wait, buy back at it, sell.
    function test_stolen_key_takes_a_bounded_part_of_the_pot() public {
        (FeeVault v, address token) = _launch(0);
        _fund(address(v), 20 ether);
        vm.deal(bot, 1_000 ether);
        vm.startPrank(bot);
        uint256 bag = Montra.trade(token, true, 600 ether, bot);
        vm.stopPrank();
        v.mark();
        vm.warp(v.markAt() + 6 minutes);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.buyback(20 ether);
        vm.prank(bot, bot);
        v.buyback(5 ether);
        vm.warp(v.markAt() + 12 minutes);
        vm.prank(bot, bot);
        vm.expectRevert(Buyback.TooMuch.selector);
        v.buyback(0.1 ether);
        eq(v.buybackPot(), 15 ether, "three quarters are safe for the day");
        vm.startPrank(bot);
        Montra.trade(token, false, bag, bot);
        vm.stopPrank();
        require(bot.balance < 1_005 ether, "never more than the budget");
    }

    /// Any split: every wei collected has one owner, and nobody gets more than their terms.
    function testFuzz_split(uint16 creatorBps, uint96 traded) public {
        Config memory c = _cfg(address(0), creatorBps % 9_001);
        bytes32 salt = keccak256("fuzz");
        c.token = Montra.TERMS.predictToken(creator, salt, 0);
        (address at,) = f.addressesOf(c);
        vm.startPrank(creator);
        Montra.launch(salt, at);
        vm.stopPrank();
        _buy(c.token, 0.001 ether + traded % 500 ether);
        FeeVault v = FeeVault(payable(f.deploy(c)));
        uint256 got = v.collect();
        require(got > 0, "fees");
        uint256 p = address(burner).balance;
        eq(p + v.creatorPot() + v.tradePot() + v.buybackPot(), got, "sum");
        eq(address(v).balance, got - p, "held");
        eq(p, got / 10, "PERPSLY");
        eq(v.creatorPot(), got * c.creatorBps / 10_000, "creator");
    }

    function test_wallet_with_code_cannot_buy_back() public {
        (FeeVault v,) = _launch(0);
        _fund(address(v), 1 ether);
        _silence();
        v.mark();
        vm.warp(block.timestamp + 6 minutes);
        // an EIP-7702 wallet: its own tx.origin, and able to pump, buy back and sell in one transaction
        vm.etch(stranger, abi.encodePacked(hex"ef0100", address(burner)));
        vm.prank(stranger, stranger);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.buyback(0.1 ether);
    }

    /// A small wallet holds the price up from before the reading until after the public buyback, then sells.
    function test_pumping_a_public_buyback_does_not_pay() public {
        uint256[4] memory pump = [uint256(1 ether), 5 ether, 25 ether, 100 ether];
        for (uint256 i; i < pump.length; i++) {
            bytes32 salt = bytes32(i + 1);
            address token = Montra.TERMS.predictToken(creator, salt, 0);
            Config memory c = _cfg(token, 0);
            (address feeVault,) = f.addressesOf(c);
            vm.startPrank(creator);
            Montra.launch(salt, feeVault);
            vm.stopPrank();
            FeeVault v = FeeVault(payable(f.deploy(c)));
            _fund(address(v), 1 ether);
            _silence();
            vm.deal(stranger, 1_000 ether);
            vm.startPrank(stranger);
            uint256 bag = Montra.trade(token, true, pump[i], stranger);
            vm.stopPrank();
            v.mark();
            vm.warp(v.markAt() + 6 minutes); // not block.timestamp, which the optimizer reads once
            vm.prank(stranger, stranger);
            v.buyback(0.25 ether);
            vm.startPrank(stranger);
            Montra.trade(token, false, bag, stranger);
            vm.stopPrank();
            emit log_named_uint("lost by the attacker (wei)", 1_000 ether - stranger.balance);
            require(stranger.balance < 1_000 ether, "pumping paid");
            vm.prank(bot);
            f.beat();
        }
    }

    function test_config_limits() public {
        address token = address(0x7);
        Config memory c = _cfg(token, 9_000);
        f.addressesOf(c);
        c.creatorBps = 9_001;
        _bad(c);
        c = _cfg(token, 0);
        c.creator = address(0);
        _bad(c);
        _bad(_cfg(address(0), 0));
        c = _cfg(token, 0);
        c.markets[0].leverage = 6;
        _bad(c);
        c.markets[0].leverage = 0;
        _bad(c);
        c.markets[0] = Market(20_000, true, 1, 100); // a dex we do not list
        _bad(c);
        c.markets = new Market[](2);
        c.markets[0] = Market(159, true, 1, 50);
        c.markets[1] = Market(159, false, 1, 50); // both sides of one market
        _bad(c);
        c.markets = new Market[](0);
        _bad(c);
        c.markets = new Market[](11);
        for (uint32 i; i < 11; i++) {
            c.markets[i] = Market(i, true, 1, i == 0 ? 10 : 9);
        }
        _bad(c);
    }

    function test_market_shares_make_a_hundred() public {
        Config memory c = _cfg(address(0xBEEF), 0);
        c.markets[0].share = 99;
        _bad(c);
        c.markets[0].share = 101;
        _bad(c);
        c.markets = new Market[](2);
        c.markets[0] = Market(159, true, 5, 100);
        c.markets[1] = Market(10_002, false, 3, 0); // a market that would never get money
        _bad(c);
        c.markets[0].share = 60;
        c.markets[1].share = 40;
        (address a,) = f.addressesOf(c);
        c.markets[0].share = 40;
        c.markets[1].share = 60;
        (address b,) = f.addressesOf(c);
        require(a != b, "shares are part of the terms");
    }

    function test_strategy_is_part_of_the_terms() public {
        Config memory c = _cfg(address(0xBEEF), 0);
        (address a,) = f.addressesOf(c);
        c.strategy = Strategy(0, 10, 100, 0, 2);
        (address b,) = f.addressesOf(c);
        require(a != b, "another strategy, another vault");
        Strategy[9] memory bad = [
            Strategy(51, 20, 25, 4, 1),
            Strategy(20, 4, 25, 4, 1),
            Strategy(20, 101, 25, 4, 1),
            Strategy(20, 20, 4, 4, 1),
            Strategy(20, 20, 201, 4, 1),
            Strategy(20, 20, 25, 9, 1),
            Strategy(20, 20, 25, 4, 3),
            Strategy(20, 20, 25, 0, 1),
            Strategy(0, 20, 25, 4, 1)
        ];
        for (uint256 i; i < bad.length; i++) {
            c.strategy = bad[i];
            _bad(c);
        }
    }

    /// The bot, and anyone else, learns a vault's terms from this event and can check them against its address.
    function test_terms_are_published() public {
        (, address token) = _launch(1_500);
        Config memory c = _cfg(token, 0);
        vm.recordLogs();
        address vault = f.deploy(c);
        Vm.Log[] memory l = vm.getRecordedLogs();
        require(l[l.length - 1].emitter == address(f), "last");
        (address feeVault,) = f.addressesOf(abi.decode(l[l.length - 1].data, (Config)));
        require(feeVault == vault, "the published terms lead to the vault");
    }

    function _bad(Config memory c) internal {
        vm.expectRevert(PerpslyFactory.BadConfig.selector);
        f.addressesOf(c);
        vm.expectRevert(PerpslyFactory.BadConfig.selector);
        f.deploy(c);
    }

    function test_no_second_init() public {
        (FeeVault v, address token) = _launch(0);
        Config memory c = _cfg(token, 1_500);
        vm.expectRevert(Buyback.NotAllowed.selector);
        v.init(c, stranger);
        FeeVault impl = FeeVault(payable(f.feeVaultImpl()));
        vm.expectRevert(Buyback.NotAllowed.selector);
        impl.init(c, stranger);
        vm.expectRevert(PerpslyFactory.AlreadyDeployed.selector);
        f.deploy(_cfg(token, 0));
    }
}
