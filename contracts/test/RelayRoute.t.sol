// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {T, Vm} from "./Vm.sol";
import {RelayRoute, RelayOrder, IPool, IToken, IWrapped} from "../src/RelayRoute.sol";

interface IPoolSwap {
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

/// Moves the pool's price, as someone attacking a transfer would.
contract Whale {
    IPool immutable pool;

    constructor(IPool p) {
        pool = p;
    }

    receive() external payable {}

    function sellHype(uint256 a) external payable {
        pool.swap(address(this), false, int256(a), 1461446703485210103287273052203988822378723970341, "");
    }

    function buyBack() external {
        int256 usdc = int256(IToken(pool.token0()).balanceOf(address(this)));
        pool.swap(address(this), true, usdc, 4295128740, "");
    }

    function uniswapV3SwapCallback(int256 a, int256 b, bytes calldata) external {
        require(msg.sender == address(pool));
        if (a > 0) require(IToken(pool.token0()).transfer(msg.sender, uint256(a)));
        if (b > 0) {
            IWrapped w = IWrapped(pool.token1());
            uint256 held = w.balanceOf(address(this));
            if (held < uint256(b)) w.deposit{value: uint256(b) - held}();
            require(w.transfer(msg.sender, uint256(b)));
        }
    }
}

/// Runs against a fork of live Elysium: the real pool and Relay's real deposit contract.
contract RelayRouteTest is T {
    address constant DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;
    address constant POOL = 0xD329b88BA62483918c3F6c9421178345cF9EEBc2;
    address constant SOLVER = 0xf70da97812CB96acDF810712Aa562db8dfA3dbEF;
    address constant REFUNDER = 0x0729E2a4716d9f7dD17858d5d504426D228697f7;
    address constant VAULT = 0x00000000000000000000000000000000BEEF0001;
    address constant FRESH = 0x00000000000000000000000000000000beef0002;
    address constant ACTIVE = 0x3f7563555aEcd96A32FF3efb3522100Cc5A0B016;
    RelayRoute r;
    IToken usdc;

    function setUp() public {
        vm.createSelectFork("https://rpc.montramarkets.xyz");
        r = new RelayRoute(DEPOSITORY, POOL, SOLVER, REFUNDER);
        usdc = r.usdc();
        vm.deal(VAULT, 100 ether);
    }

    receive() external payable {}

    function _order(uint256 amount) internal view returns (RelayOrder memory) {
        return RelayOrder(1, amount, amount * 98, amount * 100, uint32(block.timestamp + 7 days));
    }

    /// Orders Relay's own API returned on 2026-12-22, with the ids it gave them.
    function test_ids_match_relays() public view {
        _same(
            FRESH,
            RelayOrder(
                0xf4c2b88a63f8d53fbbb56dc28df72713afe9693d8faf42a41d507d3d360a6fe9,
                5e6,
                389304600,
                397249600,
                1798560686
            ),
            0xe7557b76284b036664461e42d910d1ad8cc81cc165b408e111e3286847f9c9f6
        );
        _same(
            FRESH,
            RelayOrder(
                0x98ddbffedf6ccee384d910e17b68c3c21ab3ec350d09ebfeaf2c84db2f8c6058,
                1.5e6,
                46006900,
                47774600,
                1798560687
            ),
            0x0685abd7ee30c5ec49ce5901e39270a58d62122f12b8f1e738d6dea620730132
        );
        _same(
            ACTIVE,
            RelayOrder(
                0x83f18aee9fb8d1b71979a39ae7344b255ea1e842fa0092efcc1593fd03d8d789,
                6e6,
                585157600,
                597099600,
                1798560688
            ),
            0x99054ed95bad350d01c2c863b38ee17d4f28bdf55114235990da0830f915010c
        );
        _same(
            ACTIVE,
            RelayOrder(
                0xe2c344c01a6866a9dee06dd143f0f0460267116528893a95f1a8924d29b49d54,
                1_000e6,
                97851039600,
                99847999600,
                1798560688
            ),
            0xc7457b9a9a4764d1cbd80a6003c22148b19471b9167f1c90ef752deae0a84cf6
        );
    }

    function _same(address account, RelayOrder memory o, bytes32 id) internal view {
        require(r.orderId(VAULT, account, o) == id, "id");
    }

    function test_every_term_changes_the_id() public view {
        RelayOrder memory o = _order(6e6);
        bytes32 id = r.orderId(VAULT, ACTIVE, o);
        require(r.orderId(VAULT, FRESH, o) != id, "account");
        require(r.orderId(FRESH, ACTIVE, o) != id, "refunds");
        o.minOut--;
        require(r.orderId(VAULT, ACTIVE, o) != id, "minimum");
    }

    function test_send() public {
        RelayOrder memory o = _order(300e6);
        uint256 before = usdc.balanceOf(DEPOSITORY);
        vm.recordLogs();
        vm.prank(VAULT);
        bytes32 id = r.send{value: 20 ether}(ACTIVE, o);
        eq(usdc.balanceOf(DEPOSITORY) - before, 300e6, "deposited");
        eq(address(r).balance + usdc.balanceOf(address(r)) + r.whype().balanceOf(address(r)), 0, "nothing left");
        uint256 spent = 100 ether - VAULT.balance;
        near(spent, 300e6 * r.averagePrice() / 1e18, 200, "a fair price");
        // Relay's record: the vault is the depositor, and the id is ours
        Vm.Log[] memory l = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < l.length; i++) {
            if (l[i].emitter != DEPOSITORY) continue;
            (address from, address token, uint256 a, bytes32 got) =
                abi.decode(l[i].data, (address, address, uint256, bytes32));
            require(from == VAULT && token == address(usdc) && a == 300e6 && got == id, "deposit event");
            found = true;
        }
        require(found, "no deposit");
        vm.prank(VAULT);
        vm.expectRevert(RelayRoute.BadOrder.selector);
        r.send{value: 20 ether}(ACTIVE, o); // the same order again
    }

    function test_refunded_usdc_is_used_first() public {
        vm.startPrank(DEPOSITORY); // as Relay's refund would arrive
        usdc.transfer(address(r), 5e6);
        vm.stopPrank();
        vm.prank(VAULT);
        r.send{value: 1 ether}(ACTIVE, _order(6e6));
        near(100 ether - VAULT.balance, 1e6 * r.averagePrice() / 1e18, 200, "only the missing dollar was bought");
        vm.startPrank(DEPOSITORY);
        usdc.transfer(address(r), 9e6);
        vm.stopPrank();
        uint256 had = VAULT.balance;
        vm.prank(VAULT);
        r.send{value: 1 ether}(ACTIVE, _order(7e6));
        eq(VAULT.balance, had, "no HYPE needed");
        eq(usdc.balanceOf(VAULT), 2e6, "the rest goes back");
    }

    function test_refuses_bad_orders() public {
        vm.deal(address(this), 100 ether);
        _refuse(_order(0));
        _refuse(_order(1_000e6 + 1));
        RelayOrder memory o = _order(100e6);
        o.minOut = 95.9e8; // 3% and the activation fee, and a little more
        o.minOut = o.minOut - 0.1e8;
        _refuse(o);
        o = _order(100e6);
        o.expectedOut = o.minOut - 1;
        _refuse(o);
        o = _order(100e6);
        o.deadline = uint32(block.timestamp);
        _refuse(o);
        o.deadline = uint32(block.timestamp + 9 days);
        _refuse(o);
        vm.expectRevert(RelayRoute.NotPool.selector);
        r.uniswapV3SwapCallback(0, 1, "");
        vm.expectRevert();
        r.send{value: 0.01 ether}(ACTIVE, _order(100e6)); // not enough HYPE
    }

    function _refuse(RelayOrder memory o) internal {
        vm.expectRevert(RelayRoute.BadOrder.selector);
        r.send{value: 5 ether}(ACTIVE, o);
    }

    /// Whoever holds the bot's key moves the pool first and sells after.
    function test_a_moved_pool_is_refused_and_a_small_move_hardly_pays() public {
        Whale w = new Whale(IPool(POOL));
        vm.deal(address(w), 3_000 ether);
        w.sellHype(1_500 ether);
        vm.deal(address(this), 100 ether);
        vm.expectRevert(RelayRoute.BadPrice.selector);
        r.send{value: 30 ether}(ACTIVE, _order(1_000e6));
        w.buyBack();

        uint256 start = _worth(w);
        w.sellHype(30 ether);
        r.send{value: 30 ether}(ACTIVE, _order(1_000e6));
        w.buyBack();
        // the pool's fee changes over time: at 0.045% this earns about 0.0006 HYPE, at higher fees nothing
        require(_worth(w) <= start + 0.02 ether, "at most a tenth of a percent of the transfer");
    }

    function _worth(Whale w) internal view returns (uint256) {
        return address(w).balance + r.whype().balanceOf(address(w));
    }
}
