// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {IFactory} from "./Types.sol";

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

/// @title Buyback
/// @notice Buys one token with HYPE and burns it. Shared by FeeVault and PerpslyBurner.
/// The bot may buy while it is alive. Once it has been silent for the factory's SILENCE,
/// anyone may, in small and slow portions.
abstract contract Buyback {
    uint256 public constant MAX_IMPACT_BPS = 500; // a buyback fills within 5% of the pool's price
    uint256 public constant MAX_DRIFT_BPS = 1_000; // and the price is within 10% of an older reading
    uint256 public constant MARK_MIN_AGE = 5 minutes;
    uint256 public constant MARK_MAX_AGE = 1 hours;
    // The bot's budget a day. The price checks alone would let a stolen key pump the pool, note that
    // price, and spend the whole pot at it.
    uint256 public constant DAY_BPS = 2_500;
    uint256 public constant DAY_MIN = 1 ether;
    uint256 public constant PUBLIC_MAX = 0.25 ether; // too little to be worth moving the price for
    uint256 public constant PUBLIC_EVERY = 1 hours;

    ILaunchRouter public immutable router;
    address public immutable lens;

    IFactory public factory;
    ILaunchToken public token;
    bool private entered;

    uint256 public markPrice; // tokens per HYPE, 1e18
    uint256 public markAt;
    uint256 public oldPrice; // the reading before, so refreshing the price cannot hold a buyback off
    uint256 public oldAt;
    uint256 public lastBuyback;
    uint256 public burned;
    uint256 public spent; // HYPE, over the vault's whole life
    uint256 public spendDay;
    uint256 public spentToday;

    event BoughtBack(uint256 hypeIn, uint256 tokensBurned);

    error NotAllowed();
    error TooEarly();
    error NotHypePool();
    error PriceMoved();
    error TooSmall();
    error TooMuch();

    constructor(address router_, address lens_) {
        router = ILaunchRouter(router_);
        lens = lens_;
    }

    modifier nonReentrant() {
        require(!entered, "reentered");
        entered = true;
        _;
        entered = false;
    }

    receive() external payable {}

    /// @notice HYPE that may be spent on buybacks.
    function buybackPot() public view virtual returns (uint256);

    /// @notice What the bot may still spend today: a quarter of the day's money, or 1 HYPE if that is more.
    function budgetLeft() public view returns (uint256) {
        uint256 today = block.timestamp / 1 days == spendDay ? spentToday : 0;
        uint256 budget = (buybackPot() + today) * DAY_BPS / 10_000;
        if (budget < DAY_MIN) budget = DAY_MIN;
        return budget > today ? budget - today : 0;
    }

    /// @dev Runs before a public buyback, once the bot is gone.
    function _onSilentBuyback() internal virtual {}

    /// @notice Anyone: note the pool's price, which a buyback is later held to.
    function mark() external {
        if (block.timestamp < markAt + MARK_MIN_AGE) revert TooEarly();
        (oldPrice, oldAt) = (markPrice, markAt);
        (markPrice,) = _pool();
        markAt = block.timestamp;
    }

    /// @notice The bot, or anyone once it is silent: buy the token with buyback money and burn it.
    function buyback(uint128 amount) external nonReentrant returns (uint256 out) {
        // A plain wallet only, so nobody can move the price in the same transaction. An EIP-7702 wallet
        // has code and could, although it is its own tx.origin.
        if (msg.sender != tx.origin || msg.sender.code.length != 0) revert NotAllowed();
        bool silent = factory.silent();
        if (silent) {
            // the pause does not apply: with nobody left to lift it, it would lock the money in
            if (amount > PUBLIC_MAX) revert TooMuch();
            if (block.timestamp < lastBuyback + PUBLIC_EVERY) revert TooEarly();
            _onSilentBuyback();
        } else {
            if (msg.sender != factory.operator() || factory.paused()) revert NotAllowed();
            if (block.timestamp < lastBuyback + MARK_MIN_AGE) revert TooEarly();
        }
        if (amount == 0 || amount > buybackPot()) revert TooSmall();
        if (!silent) {
            if (amount > budgetLeft()) revert TooMuch();
            if (block.timestamp / 1 days != spendDay) (spendDay, spentToday) = (block.timestamp / 1 days, 0);
            spentToday += amount;
        }
        out = _buyAndBurn(amount);
    }

    function _buyAndBurn(uint128 amount) private returns (uint256 out) {
        bool fresh = block.timestamp < markAt + MARK_MIN_AGE;
        uint256 refPrice = fresh ? oldPrice : markPrice;
        if (block.timestamp > (fresh ? oldAt : markAt) + MARK_MAX_AGE) revert TooEarly();
        (uint256 price, uint256 feePips) = _pool();
        // fewer tokens per HYPE than the older reading means somebody pumped it
        if (price * 10_000 < refPrice * (10_000 - MAX_DRIFT_BPS)) revert PriceMoved();
        uint256 fair = uint256(amount) * price / 1e18 * (1e6 - feePips) / 1e6;
        uint256 minOut = fair * (10_000 - MAX_IMPACT_BPS) / 10_000;
        lastBuyback = block.timestamp;
        spent += amount;

        uint256 before = token.balanceOf(address(this));
        router.swapExactIn{value: amount}(
            ExactIn(_key(), true, amount, uint128(minOut), address(this), block.timestamp)
        );
        out = token.balanceOf(address(this)) - before;
        if (out < minOut) revert PriceMoved();
        token.burn(out);
        burned += out;
        emit BoughtBack(amount, out);
    }

    /// @dev The token's pool on Montra. Only pools quoted in HYPE, which is address zero.
    function _key() internal view returns (PoolKey memory key) {
        key = ILaunchHook(token.hook()).poolKey(token.poolId());
        if (key.currency0 != address(0)) revert NotHypePool();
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
