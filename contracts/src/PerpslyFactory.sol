// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config} from "./Types.sol";

interface IVault {
    function init(Config calldata cfg, address peer) external;
}

/// @title PerpslyFactory
/// @notice Deployed with the same init code on Elysium and HyperEVM, so it has the same address on both
/// and each vault can compute where its other half lives without trusting anyone to say so.
contract PerpslyFactory {
    uint256 public constant HYPEREVM = 999;

    address public immutable feeVaultImpl; // Elysium
    address public immutable tradeVaultImpl; // HyperEVM

    address public owner;
    address public pendingOwner;
    address public operator; // the bot: may only call the bounded functions of the vaults
    bool public paused; // stops new positions and buybacks, never closing or going home

    event VaultDeployed(address indexed vault, address indexed peer, address indexed token, address creator);
    event OperatorSet(address operator);
    event PausedSet(bool paused);
    event OwnerSet(address owner);

    error NotOwner();
    error AlreadyDeployed();
    error BadConfig();

    constructor(address feeImpl, address tradeImpl, address owner_, address operator_) {
        feeVaultImpl = feeImpl;
        tradeVaultImpl = tradeImpl;
        owner = owner_;
        operator = operator_;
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

    /// @notice First half of a two step handover: the new owner has to accept.
    function transferOwnership(address o) external onlyOwner {
        pendingOwner = o;
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnerSet(msg.sender);
    }

    /// @notice Where the two vaults of a config live, whether or not they are deployed yet.
    function addressesOf(Config calldata cfg) public view returns (address feeVault, address tradeVault) {
        bytes32 id = keccak256(abi.encode(cfg));
        feeVault = _predict(feeVaultImpl, id);
        tradeVault = _predict(tradeVaultImpl, id);
    }

    /// @notice Deploy this chain's half of a config. Anyone may: the address already fixes every term.
    function deploy(Config calldata cfg) external returns (address vault) {
        if (cfg.buybackBps > 10_000 || cfg.markets.length == 0 || cfg.markets.length > 10) revert BadConfig();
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
        emit VaultDeployed(vault, peer, cfg.token, cfg.creator);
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
