// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config, Market, IFactory} from "./Types.sol";
import {Core} from "./Core.sol";

interface IInbox {
    function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) external view returns (uint256);
    function createRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256);
}

/// @title TradeVault
/// @notice HyperEVM half. The contract itself owns the HyperCore account and places every order.
/// The bot chooses when to trade; the contract decides which markets, which side, how much
/// leverage, how far from the oracle, how much a day, and the only place money can go: home.
contract TradeVault {
    uint256 public constant MAX_SLIPPAGE_BPS = 100; // from the oracle price
    uint256 public constant TURNOVER_X = 3; // a day's volume, as a multiple of full exposure
    uint256 public constant REVOKE_DELAY = 10 minutes;
    uint256 public constant STALE_AFTER = 14 days;
    uint32 public constant XYZ_DEX = 1;
    uint256 constant HOME_GAS = 100_000;

    enum Stage {
        New,
        Setup,
        Live
    }

    IFactory public factory; // set by the first init, which the factory calls in the deploying transaction
    IInbox public immutable inbox;

    address public peer;
    address public token;
    Market[] public markets;
    Stage public stage;
    uint256 public liveAt;
    uint256 public lastBotAction;
    uint256 public day;
    uint256 public turnoverToday; // 1e6 dollars
    uint256 public dayLimit; // 1e6 dollars

    event SetupStarted(address agent);
    event Live(uint256 at);
    event ToCore(uint256 amount);
    event Ordered(uint32 perp, bool isBuy, uint64 px, uint64 sz, bool reduceOnly);
    event Converted(bool hypeToUsdc, uint64 px, uint64 sz);
    event HomeFromCore(uint64 amount);
    event HomeToElysium(uint256 amount, uint256 ticket);

    error NotAllowed();
    error WrongStage();
    error NotActivated();
    error NotIsolated(uint32 perp);
    error BadMarket();
    error BadPrice();
    error DayLimit();

    constructor(address inbox_) {
        inbox = IInbox(inbox_);
        peer = address(this); // locks the implementation
    }

    receive() external payable {}

    /// @notice Called once, by the factory, in the transaction that deploys the clone.
    function init(Config calldata cfg, address peer_) external {
        if (peer != address(0)) revert NotAllowed();
        factory = IFactory(msg.sender);
        peer = peer_;
        token = cfg.token;
        for (uint256 i; i < cfg.markets.length; i++) {
            Market calldata m = cfg.markets[i];
            if (m.perp >= 10_000 && m.perp / 10_000 != XYZ_DEX) revert BadMarket();
            if (m.leverage == 0 || m.leverage > Core.info(m.perp).maxLeverage) revert BadMarket();
            for (uint256 j; j < i; j++) {
                if (cfg.markets[j].perp == m.perp) revert BadMarket();
            }
            markets.push(m);
        }
        lastBotAction = block.timestamp;
    }

    modifier onlyBot() {
        if (msg.sender != factory.operator()) revert NotAllowed();
        lastBotAction = block.timestamp;
        _;
    }

    /// @dev The bot, or anyone once the bot has been silent for STALE_AFTER.
    modifier botOrStale() {
        if (msg.sender == factory.operator()) lastBotAction = block.timestamp;
        else if (block.timestamp < lastBotAction + STALE_AFTER) revert NotAllowed();
        _;
    }

    // Setup. CoreWriter has no action for leverage or isolated margin, so a throwaway key sets
    // them before any fee money can reach the account (toCore waits for Live). The contract then
    // checks the result itself and drops the key.

    /// @notice Register the throwaway key. Refused once the vault is live.
    function startSetup(address agent) external onlyBot {
        if (stage == Stage.Live) revert WrongStage();
        if (!Core.exists(address(this))) revert NotActivated();
        stage = Stage.Setup;
        Core.setUnified(address(this));
        Core.setAgent(agent);
        emit SetupStarted(agent);
    }

    /// @notice Check every market's margin mode and leverage, then drop the key and go live after a delay.
    function finishSetup() external onlyBot {
        if (stage != Stage.Setup) revert WrongStage();
        for (uint256 i; i < markets.length; i++) {
            _checkIsolated(markets[i], Core.position(address(this), markets[i].perp));
        }
        stage = Stage.Live;
        liveAt = block.timestamp + REVOKE_DELAY;
        Core.setAgent(_nobody());
        emit Live(liveAt);
    }

    /// @notice Anyone, any time after setup: replace whatever key might still be registered.
    function revokeAgent() external {
        if (stage != Stage.Live) revert WrongStage();
        Core.setAgent(_nobody());
    }

    /// @dev An address without a key. Fresh each time, because HyperCore may refuse one it already knows.
    function _nobody() private view returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("perpsly nobody", address(this), block.number)))));
    }

    modifier whenLive() {
        if (stage != Stage.Live || block.timestamp < liveAt) revert WrongStage();
        _;
    }

    // Money in

    /// @notice HYPE that arrived from Elysium goes to this contract's own HyperCore account.
    function toCore(uint256 amount) external onlyBot whenLive {
        if (factory.paused()) revert NotAllowed();
        (bool ok,) = Core.HYPE_SYSTEM.call{value: amount}("");
        require(ok, "system");
        emit ToCore(amount);
    }

    /// @notice Swap between HYPE and USDC on the spot book, held to the HYPE oracle.
    function convert(bool hypeToUsdc, uint64 px, uint64 sz) external botOrStale whenLive {
        // buying HYPE is how profit goes home; selling it is how margin comes in
        if (hypeToUsdc && (msg.sender != factory.operator() || factory.paused())) revert NotAllowed();
        _checkPrice(!hypeToUsdc, px, Core.oracle(Core.HYPE_PERP, 2));
        _count(px, sz);
        Core.order(Core.HYPE_SPOT_ASSET, !hypeToUsdc, px, sz, false);
        emit Converted(hypeToUsdc, px, sz);
    }

    // Trading

    /// @notice Open or add to a position, on the side and at the leverage the config fixes.
    /// @param i index of the market in the config
    /// @param px limit price, 1e8 * dollars
    /// @param sz size, 1e8 * units
    function open(uint256 i, uint64 px, uint64 sz) external onlyBot whenLive {
        if (factory.paused()) revert NotAllowed();
        _order(markets[i], markets[i].long, px, sz, false);
    }

    /// @notice Reduce-only, so it can never flip a position. Works while paused, and for anyone if the bot is gone.
    function close(uint256 i, uint64 px, uint64 sz) external botOrStale whenLive {
        _order(markets[i], !markets[i].long, px, sz, true);
    }

    function _order(Market memory m, bool isBuy, uint64 px, uint64 sz, bool reduceOnly) private {
        if (!reduceOnly) _checkIsolated(m, Core.position(address(this), m.perp));
        _checkPrice(isBuy, px, Core.oracle(m.perp, Core.info(m.perp).szDecimals));
        // closing is never refused for volume while paused or stale: getting out matters more
        if (!reduceOnly || (msg.sender == factory.operator() && !factory.paused())) _count(px, sz);
        Core.order(m.perp < 10_000 ? m.perp : 100_000 + m.perp, isBuy, px, sz, reduceOnly);
        emit Ordered(m.perp, isBuy, px, sz, reduceOnly);
    }

    // Money out: only to this contract, then only to this token's FeeVault on Elysium

    /// @notice Bring HYPE from HyperCore back to this contract.
    function homeFromCore(uint64 amount) external botOrStale whenLive {
        Core.spotSend(Core.HYPE_SYSTEM, Core.HYPE, amount);
        emit HomeFromCore(amount);
    }

    /// @notice Send HYPE to the FeeVault over Elysium's inbox. Any refund goes to the FeeVault too.
    function homeToElysium(uint256 amount, uint256 maxGasPrice) external botOrStale returns (uint256 ticket) {
        if (maxGasPrice > 100 gwei) revert BadPrice();
        uint256 submission = inbox.calculateRetryableSubmissionFee(0, block.basefee) * 2;
        uint256 cost = submission + HOME_GAS * maxGasPrice;
        ticket = inbox.createRetryableTicket{value: amount}(
            peer, amount - cost, submission, peer, peer, HOME_GAS, maxGasPrice, ""
        );
        emit HomeToElysium(amount, ticket);
    }

    // Limits

    function _checkIsolated(Market memory m, Core.Position memory p) private pure {
        if (!p.isIsolated || p.leverage != m.leverage) revert NotIsolated(m.perp);
    }

    function _checkPrice(bool isBuy, uint256 px, uint256 fair) private pure {
        if (px == 0) revert BadPrice();
        if (isBuy ? px * 10_000 > fair * (10_000 + MAX_SLIPPAGE_BPS) : px * 10_000 < fair * (10_000 - MAX_SLIPPAGE_BPS))
        {
            revert BadPrice();
        }
    }

    /// @dev Caps a day's volume, so a stolen bot key cannot grind the vault away on spread and fees.
    function _count(uint256 px, uint256 sz) private {
        if (block.timestamp / 1 days != day) {
            day = block.timestamp / 1 days;
            turnoverToday = 0;
        }
        uint256 limit = exposure() * TURNOVER_X;
        if (turnoverToday == 0 || limit > dayLimit) dayLimit = limit;
        turnoverToday += px * sz / 1e10;
        if (turnoverToday > dayLimit) revert DayLimit();
    }

    /// @notice Open notional plus what the free balance could open at the highest leverage, in 1e6 dollars.
    function exposure() public view returns (uint256 usd) {
        uint256 maxLev = 1;
        for (uint256 i; i < markets.length; i++) {
            Market memory m = markets[i];
            if (m.leverage > maxLev) maxLev = m.leverage;
            int64 szi = Core.position(address(this), m.perp).szi;
            uint256 abs = uint256(uint64(szi < 0 ? -szi : szi));
            uint8 d = Core.info(m.perp).szDecimals;
            usd += abs * Core.oracle(m.perp, d) / 10 ** d / 100;
        }
        uint256 cash = Core.spotFree(address(this), Core.USDC) / 100;
        cash += uint256(Core.spotFree(address(this), Core.HYPE)) * Core.oracle(Core.HYPE_PERP, 2) / 1e10;
        usd += cash * maxLev;
    }

    function marketCount() external view returns (uint256) {
        return markets.length;
    }
}
