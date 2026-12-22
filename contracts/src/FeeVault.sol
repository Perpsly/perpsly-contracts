// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config, IFactory} from "./Types.sol";

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct ExactIn {
    PoolKey key;
    bool zeroForOne;
    uint128 amountIn;
    uint128 minAmountOut;
    address recipient;
    uint256 deadline;
}

interface ILaunchToken {
    function poolId() external view returns (bytes32);
    function hook() external view returns (address);
    function burn(uint256 amount) external;
    function balanceOf(address a) external view returns (uint256);
}

interface ILaunchHook {
    function claim(bytes32 poolId, address to) external returns (uint256);
    function poolKey(bytes32 poolId) external view returns (PoolKey memory);
    function recipientOf(bytes32 poolId) external view returns (address);
    function updateRecipient(bytes32 poolId, address to) external;
}

interface ILaunchRouter {
    function swapExactIn(ExactIn calldata s) external payable returns (uint256);
}

interface IArbSys {
    function withdrawEth(address destination) external payable returns (uint256);
}

/// @title FeeVault
/// @notice Elysium half. Montra pays the token's creator fees to this address.
/// HYPE can leave it in exactly two ways: spent on a buyback of the token itself, which is burned,
/// or bridged to this token's own TradeVault.
contract FeeVault {
    IArbSys constant ARBSYS = IArbSys(address(100));
    uint256 public constant MIN_BRIDGE = 0.2 ether;
    uint256 public constant MAX_IMPACT_BPS = 500; // a buyback fills within 5% of the pool's price
    uint256 public constant MAX_DRIFT_BPS = 1_000; // and the price is within 10% of an older reading
    uint256 public constant MARK_MIN_AGE = 5 minutes;
    uint256 public constant MARK_MAX_AGE = 1 hours;
    uint256 public constant LEAVE_DELAY = 7 days;

    IFactory public factory; // set by the first init, which the factory calls in the deploying transaction
    ILaunchRouter public immutable router;
    address public immutable lens;

    address public peer;
    address public creator;
    ILaunchToken public token;
    uint16 public buybackBps;
    bool public creatorCanLeave;
    bool private entered;

    uint256 public tradePot; // waiting to be bridged; everything else held is for buybacks
    uint256 public markPrice; // tokens per HYPE, 1e18
    uint256 public markAt;
    uint256 public oldPrice; // the reading before, so refreshing the price cannot hold a buyback off
    uint256 public oldAt;
    uint256 public lastBuyback;
    uint256 public leaveAt;
    uint256 public burned;

    event Collected(uint256 amount, uint256 toTrade);
    event Bridged(uint256 amount, uint256 withdrawalId);
    event BoughtBack(uint256 hypeIn, uint256 tokensBurned);
    event LeaveRequested(uint256 at);
    event Left(address to);

    error NotAllowed();
    error TooEarly();
    error NotHypePool();
    error PriceMoved();
    error TooSmall();

    constructor(address router_, address lens_) {
        router = ILaunchRouter(router_);
        lens = lens_;
        peer = address(this); // locks the implementation
    }

    modifier nonReentrant() {
        require(!entered, "reentered");
        entered = true;
        _;
        entered = false;
    }

    receive() external payable {}

    /// @notice Called once, by the factory, in the transaction that deploys the clone.
    function init(Config calldata cfg, address peer_) external {
        if (peer != address(0)) revert NotAllowed();
        factory = IFactory(msg.sender);
        peer = peer_;
        creator = cfg.creator;
        token = ILaunchToken(cfg.token);
        buybackBps = cfg.buybackBps;
        creatorCanLeave = cfg.creatorCanLeave;
    }

    /// @notice Anyone: pull what Montra owes and split it.
    function collect() public nonReentrant returns (uint256 got) {
        bytes32 id = token.poolId();
        ILaunchHook hook = ILaunchHook(token.hook());
        if (hook.poolKey(id).currency0 != address(0)) revert NotHypePool();
        uint256 before = address(this).balance;
        hook.claim(id, address(this));
        got = address(this).balance - before;
        uint256 toTrade = got * (10_000 - buybackBps) / 10_000;
        tradePot += toTrade;
        emit Collected(got, toTrade);
    }

    /// @notice Anyone: send the trading share to this token's vault on HyperEVM, over Elysium's own bridge.
    function bridge() external nonReentrant returns (uint256 amount) {
        amount = tradePot;
        if (amount < MIN_BRIDGE) revert TooSmall();
        tradePot = 0;
        uint256 id = ARBSYS.withdrawEth{value: amount}(peer);
        emit Bridged(amount, id);
    }

    /// @notice Anyone: note the pool's price, which a buyback is later held to.
    function mark() external {
        if (block.timestamp < markAt + MARK_MIN_AGE) revert TooEarly();
        (oldPrice, oldAt) = (markPrice, markAt);
        (markPrice,) = _pool();
        markAt = block.timestamp;
    }

    /// @notice The bot: buy the token with buyback money and burn it.
    function buyback(uint128 amount) external nonReentrant returns (uint256 out) {
        if (msg.sender != factory.operator() || msg.sender != tx.origin || factory.paused()) revert NotAllowed();
        if (amount == 0 || amount > address(this).balance - tradePot) revert TooSmall();
        if (block.timestamp < lastBuyback + MARK_MIN_AGE) revert TooEarly();
        bool fresh = block.timestamp < markAt + MARK_MIN_AGE;
        uint256 refPrice = fresh ? oldPrice : markPrice;
        if (block.timestamp > (fresh ? oldAt : markAt) + MARK_MAX_AGE) revert TooEarly();
        (uint256 price, uint256 feePips) = _pool();
        // fewer tokens per HYPE than the older reading means somebody pumped it
        if (price * 10_000 < refPrice * (10_000 - MAX_DRIFT_BPS)) revert PriceMoved();
        uint256 fair = uint256(amount) * price / 1e18 * (1e6 - feePips) / 1e6;
        uint256 minOut = fair * (10_000 - MAX_IMPACT_BPS) / 10_000;
        lastBuyback = block.timestamp;

        bytes32 id = token.poolId();
        uint256 before = token.balanceOf(address(this));
        router.swapExactIn{value: amount}(
            ExactIn(
                ILaunchHook(token.hook()).poolKey(id), true, amount, uint128(minOut), address(this), block.timestamp
            )
        );
        out = token.balanceOf(address(this)) - before;
        if (out < minOut) revert PriceMoved();
        token.burn(out);
        burned += out;
        emit BoughtBack(amount, out);
    }

    /// @notice The creator, only if the token launched with that right: take the fee stream back after a delay.
    function requestLeave() external {
        if (msg.sender != creator || !creatorCanLeave) revert NotAllowed();
        leaveAt = block.timestamp + LEAVE_DELAY;
        emit LeaveRequested(leaveAt);
    }

    /// @notice Finish leaving. Fees earned until now are collected first and stay in the vault.
    function leave() external {
        if (msg.sender != creator || leaveAt == 0) revert NotAllowed();
        if (block.timestamp < leaveAt) revert TooEarly();
        collect(); // what was earned until now stays with the vault
        ILaunchHook(token.hook()).updateRecipient(token.poolId(), creator);
        emit Left(creator);
    }

    /// @notice HYPE held for buybacks, profit sent home included.
    function buybackPot() external view returns (uint256) {
        return address(this).balance - tradePot;
    }

    /// @dev Pool price in tokens per HYPE and what a buy pays now. PoolView is 50 static words:
    /// 28 is sqrtPriceX96, 38 is buyEffectiveTotalFee. HYPE is always currency0 (address zero).
    function _pool() private view returns (uint256 price, uint256 feePips) {
        (bool ok, bytes memory r) =
            lens.staticcall(abi.encodeWithSignature("poolView(address,bytes32)", token.hook(), token.poolId()));
        require(ok && r.length == 1600, "lens");
        uint256 sqrtP;
        assembly {
            sqrtP := mload(add(r, 928)) // 32 + 28 * 32
            feePips := mload(add(r, 1248)) // 32 + 38 * 32
        }
        // (sqrtP / 2^96)^2 * 1e18, split so it cannot overflow for any real price
        uint256 x = sqrtP * 1e9 >> 96;
        price = x * x;
    }
}
