// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config, Market, Strategy} from "./Types.sol";
import {Buyback} from "./Buyback.sol";
import {PerpslyBurner} from "./PerpslyBurner.sol";

interface IVault {
    function init(Config calldata cfg, address peer) external;
}

/// @title PerpslyFactory
/// @notice Deployed with the same init code on Elysium and HyperEVM, so it has the same address on both
/// and each vault can compute where its other half lives without trusting anyone to say so.
contract PerpslyFactory {
    uint256 public constant HYPEREVM = 999;
    uint256 public constant SILENCE = 30 days;
    uint256 public constant ROUTE_DELAY = 3 days;
    uint256 public constant MAX_CREATOR_BPS = 9_000; // all that PERPSLY's tenth leaves
    uint256 public constant MAX_MARKETS = 10;
    uint8 public constant MAX_LEVERAGE = 5;
    uint8 public constant MAX_RESERVE = 50;
    uint8 public constant MAX_DIP_BUYS = 8;
    uint32 public constant XYZ_DEX = 1; // the one HIP-3 dex we list

    address public immutable feeVaultImpl; // Elysium
    address public immutable tradeVaultImpl; // HyperEVM
    address public immutable burner; // Elysium: buys back PERPSLY

    address public owner;
    address public pendingOwner;
    address public operator; // the bot: may only call the bounded functions of the vaults
    bool public paused; // stops new positions and buybacks, never closing or going home
    uint256 public lastBeat; // the bot's last sign of life
    address public route; // Elysium: the fast way from a FeeVault to its token's HyperCore account
    address public nextRoute;
    uint256 public nextRouteAt; // zero when no change is waiting

    event VaultDeployed(address indexed vault, address indexed peer, address indexed token, Config terms);
    event OperatorSet(address operator);
    event PausedSet(bool paused);
    event OwnerSet(address owner);
    event OwnerProposed(address owner);
    event Beat();
    event RouteProposed(address route, uint256 at);
    event RouteSet(address route);

    error NotOwner();
    error AlreadyDeployed();
    error BadConfig();
    error NotOperator();
    error TooEarly();

    /// @param perpsly address PERPSLY has or will launch at; zero leaves the burner out, and FeeVault
    /// refuses to work without one
    /// @param route_ the RelayRoute on Elysium, or zero to start with the official bridge alone
    constructor(
        address feeImpl,
        address tradeImpl,
        address owner_,
        address operator_,
        address perpsly,
        address route_
    ) {
        feeVaultImpl = feeImpl;
        tradeVaultImpl = tradeImpl;
        owner = owner_;
        operator = operator_;
        route = route_;
        lastBeat = block.timestamp;
        // skipped on HyperEVM at run time, so the init code and this address stay the same on both chains
        if (block.chainid != HYPEREVM && perpsly != address(0)) {
            Buyback fee = Buyback(payable(feeImpl));
            burner = address(new PerpslyBurner(address(fee.router()), fee.lens(), perpsly));
        }
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Replace the bot. Existing vaults follow at once, because they read it from here.
    function setOperator(address o) external onlyOwner {
        operator = o;
        emit OperatorSet(o);
    }

    /// @notice Stop or resume opening positions, funding HyperCore and buybacks, for every vault.
    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice Announce another fast route, or zero for none. Relay may change its order format, and vaults
    /// cannot be changed. A route handles only fees on their way to trading, but a bad one could take them,
    /// so everyone can see it coming.
    function proposeRoute(address r) external onlyOwner {
        nextRoute = r;
        nextRouteAt = block.timestamp + ROUTE_DELAY;
        emit RouteProposed(r, nextRouteAt);
    }

    /// @notice Use the announced route, once the delay has passed.
    function applyRoute() external onlyOwner {
        if (nextRouteAt == 0 || block.timestamp < nextRouteAt) revert TooEarly();
        route = nextRoute;
        nextRouteAt = 0;
        emit RouteSet(route);
    }

    /// @notice The bot's sign of life, expected at least daily.
    function beat() external {
        if (msg.sender != operator) revert NotOperator();
        lastBeat = block.timestamp;
        emit Beat();
    }

    /// @notice True once the bot has given no sign of life for SILENCE. Creators may then take their
    /// fee streams back and anyone may run buybacks. The next beat ends it.
    function silent() external view returns (bool) {
        return block.timestamp >= lastBeat + SILENCE;
    }

    /// @notice First half of a two step handover: the new owner has to accept.
    function transferOwnership(address o) external onlyOwner {
        pendingOwner = o;
        emit OwnerProposed(o);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnerSet(msg.sender);
    }

    /// @notice Where the two vaults of a config live, whether or not they are deployed yet.
    /// Reverts for a config that could not be deployed, so fees never point at such an address.
    function addressesOf(Config calldata cfg) public view returns (address feeVault, address tradeVault) {
        _check(cfg);
        bytes32 id = keccak256(abi.encode(cfg));
        feeVault = _predict(feeVaultImpl, id);
        tradeVault = _predict(tradeVaultImpl, id);
    }

    /// @notice Deploy this chain's half of a config. Anyone may: the address already fixes every term.
    function deploy(Config calldata cfg) external returns (address vault) {
        (address feeVault, address tradeVault) = addressesOf(cfg);
        bool hyper = block.chainid == HYPEREVM;
        address peer;
        (vault, peer) = hyper ? (tradeVault, feeVault) : (feeVault, tradeVault);
        if (vault.code.length != 0) revert AlreadyDeployed();
        bytes memory code = _cloneCode(hyper ? tradeVaultImpl : feeVaultImpl);
        bytes32 id = keccak256(abi.encode(cfg));
        address made;
        assembly {
            made := create2(0, add(code, 32), mload(code), id)
        }
        require(made == vault, "create2");
        IVault(vault).init(cfg, peer);
        emit VaultDeployed(vault, peer, cfg.token, cfg);
    }

    /// @dev The same answer on both chains, so one half can never be deployed without the other.
    function _check(Config calldata cfg) private pure {
        uint256 n = cfg.markets.length;
        if (cfg.creator == address(0) || cfg.token == address(0)) revert BadConfig();
        if (cfg.creatorBps > MAX_CREATOR_BPS) revert BadConfig();
        if (n == 0 || n > MAX_MARKETS) revert BadConfig();
        uint256 shares;
        for (uint256 i; i < n; i++) {
            Market calldata m = cfg.markets[i];
            if (m.perp >= 10_000 && m.perp / 10_000 != XYZ_DEX) revert BadConfig();
            if (m.leverage == 0 || m.leverage > MAX_LEVERAGE) revert BadConfig();
            if (m.share == 0) revert BadConfig();
            shares += m.share;
            for (uint256 j; j < i; j++) {
                if (cfg.markets[j].perp == m.perp) revert BadConfig();
            }
        }
        if (shares != 100) revert BadConfig();
        _checkStrategy(cfg.strategy);
    }

    function _checkStrategy(Strategy calldata s) private pure {
        if (s.takeProfitSize < 5 || s.takeProfitSize > 100) revert BadConfig();
        if (s.takeProfitAt < 5 || s.takeProfitAt > 200) revert BadConfig();
        if (s.reserve > MAX_RESERVE || s.dipBuys > MAX_DIP_BUYS || s.dipMode > 2) revert BadConfig();
        // a reserve with nothing to spend it on would never be used, and dip buys need one
        if ((s.reserve == 0) != (s.dipBuys == 0)) revert BadConfig();
    }

    /// @dev EIP-1167 minimal proxy init code.
    function _cloneCode(address impl) private pure returns (bytes memory) {
        return
            abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3");
    }

    function _predict(address impl, bytes32 id) private view returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), id, keccak256(_cloneCode(impl))))))
        );
    }
}
