// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config, IFactory} from "./Types.sol";
import {Buyback, ILaunchHook, ILaunchToken} from "./Buyback.sol";
import {IRelayRoute, IToken, RelayOrder} from "./RelayRoute.sol";

interface IArbSys {
    function withdrawEth(address destination) external payable returns (uint256);
}

/// @title FeeVault
/// @notice Elysium half. Montra pays the token's creator fees to this address. A tenth of them buys
/// back PERPSLY and the creator may keep a share fixed at launch. All the rest is sent to the token's
/// own TradeVault. Money that comes home buys the token back and burns it, less the creator's part of profit.
contract FeeVault is Buyback {
    IArbSys constant ARBSYS = IArbSys(address(100));
    uint256 public constant PERPSLY_BPS = 1_000; // of collected fees; profit sent home is not charged
    uint256 public constant PROFIT_BPS = 2_000; // of money sent home, the most the creator can be given
    uint256 public constant MIN_BRIDGE = 0.2 ether;
    uint256 public constant BRIDGE_AFTER = 2 days; // without a transfer, anyone may use the slow bridge
    IToken public constant USDC = IToken(0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65);

    address public peer;
    address public creator;
    uint16 public creatorBps;

    uint256 public tradePot; // waiting to be sent to HyperCore
    uint256 public creatorPot; // waiting for the creator; everything else held is for buybacks
    uint256 public rewarded; // the creator's part of profit, over the vault's whole life
    uint256 private swept; // trading money that joined the buybacks without ever being traded
    uint256 public lastSent;

    event Collected(uint256 amount, uint256 toPerpsly, uint256 toCreator, uint256 toTrade);
    event Bridged(uint256 amount, uint256 withdrawalId);
    event Relayed(uint256 usdc, uint256 hypeSpent, bytes32 id);
    event CreatorRewarded(uint256 amount);
    event CreatorPaid(address to, uint256 amount);
    event StreamReclaimed(address to);

    constructor(address router_, address lens_) Buyback(router_, lens_) {
        peer = address(this); // locks the implementation
    }

    /// @notice Called once, by the factory, in the transaction that deploys the clone.
    function init(Config calldata cfg, address peer_) external {
        if (peer != address(0)) revert NotAllowed();
        factory = IFactory(msg.sender);
        require(factory.burner() != address(0), "no burner");
        peer = peer_;
        creator = cfg.creator;
        token = ILaunchToken(cfg.token);
        creatorBps = cfg.creatorBps;
        lastSent = block.timestamp;
    }

    /// @notice Anyone: pull what Montra owes and split it.
    function collect() public nonReentrant returns (uint256 got) {
        _key(); // HYPE pools only
        uint256 before = address(this).balance;
        ILaunchHook(token.hook()).claim(token.poolId(), address(this));
        got = address(this).balance - before;
        uint256 toPerpsly = got * PERPSLY_BPS / 10_000;
        uint256 toCreator = got * creatorBps / 10_000;
        uint256 toTrade = got - toPerpsly - toCreator;
        creatorPot += toCreator;
        tradePot += toTrade;
        // our own contract, which accepts any plain transfer
        (bool ok,) = factory.burner().call{value: toPerpsly}("");
        require(ok, "burner");
        emit Collected(got, toPerpsly, toCreator, toTrade);
    }

    /// @notice The bot: send trading money to this token's HyperCore account in seconds, through Relay.
    /// The bot brings the quote, but the account is always this vault's peer. What the order does not need
    /// stays for the next one, and so does USDC that Relay refunded.
    function relay(RelayOrder calldata o) external nonReentrant returns (bytes32 id) {
        if (msg.sender != factory.operator() || factory.paused() || factory.silent()) revert NotAllowed();
        address route = factory.route();
        if (route == address(0)) revert NotAllowed();
        uint256 pot = tradePot;
        uint256 rest = address(this).balance - pot;
        tradePot = 0;
        lastSent = block.timestamp;
        uint256 refunded = USDC.balanceOf(address(this));
        if (refunded != 0) require(USDC.transfer(route, refunded), "usdc");
        id = IRelayRoute(route).send{value: pot}(peer, o);
        uint256 left = address(this).balance - rest;
        tradePot = left;
        emit Relayed(o.amount, pot > left ? pot - left : 0, id);
    }

    /// @notice Send the trading share to this token's vault on HyperEVM over Elysium's own bridge, which takes
    /// about a day. The bot's way out if Relay does not work, and anyone's if nothing was sent for BRIDGE_AFTER.
    /// Refused once the bot is silent, because nobody would trade it there.
    function bridge() external nonReentrant returns (uint256 amount) {
        if (factory.silent()) revert NotAllowed();
        if (msg.sender != factory.operator() && block.timestamp < lastSent + BRIDGE_AFTER) revert TooEarly();
        amount = tradePot;
        if (amount < MIN_BRIDGE) revert TooSmall();
        tradePot = 0;
        lastSent = block.timestamp;
        uint256 id = ARBSYS.withdrawEth{value: amount}(peer);
        emit Bridged(amount, id);
    }

    /// @notice The bot: set aside the creator's fifth of a profit that came home. The contract cannot tell
    /// profit from returned margin, so it holds the bot to a fifth of everything that ever came home.
    function rewardCreator(uint256 amount) external nonReentrant {
        if (msg.sender != factory.operator() || factory.paused() || factory.silent()) revert NotAllowed();
        if (amount == 0) revert TooSmall();
        if (amount > rewardLeft()) revert TooMuch();
        rewarded += amount;
        creatorPot += amount;
        emit CreatorRewarded(amount);
    }

    /// @notice The most that may be set aside for the creator now.
    function rewardLeft() public view returns (uint256 left) {
        uint256 pot = buybackPot();
        uint256 most = (pot + spent + rewarded - swept) * PROFIT_BPS / 10_000;
        left = most > rewarded ? most - rewarded : 0;
        if (left > pot) left = pot;
    }

    /// @notice The creator: withdraw everything kept for them, to any address.
    function claimCreator(address to) external nonReentrant returns (uint256 amount) {
        if (msg.sender != creator || to == address(0)) revert NotAllowed();
        amount = creatorPot;
        if (amount == 0) revert TooSmall();
        creatorPot = 0;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "creator");
        emit CreatorPaid(to, amount);
    }

    /// @notice The creator, only once the bot is silent: take the fee stream back for good.
    /// Fees earned until now are collected and split first.
    function reclaimStream() external {
        if (msg.sender != creator || !factory.silent()) revert NotAllowed();
        collect();
        ILaunchHook(token.hook()).updateRecipient(token.poolId(), creator);
        emit StreamReclaimed(creator);
    }

    /// @notice HYPE held for buybacks: what came home, less the creator's part.
    function buybackPot() public view override returns (uint256) {
        return address(this).balance - tradePot - creatorPot;
    }

    /// @dev Money meant for trading has nobody to trade it, so it buys the token back too.
    function _onSilentBuyback() internal override {
        swept += tradePot;
        tradePot = 0;
    }
}
