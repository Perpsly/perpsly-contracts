// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @notice One perp market a token trades. `perp` is the index the HyperCore precompiles use:
/// the plain index on the main dex, dex * 10000 + index on a HIP-3 dex (xyz:NVDA = 10002).
struct Market {
    uint32 perp;
    bool long;
    uint8 leverage;
}

/// @notice Everything a token's vaults are bound to. Both vault addresses are derived from its hash,
/// so nobody can put a vault with other terms at an address a creator already points fees to.
struct Config {
    address creator;
    address token;
    uint16 buybackBps; // share of fees that stays on Elysium for buybacks
    bool creatorCanLeave; // may the creator take the fee stream back (after a delay)
    Market[] markets;
    bytes32 salt;
}

interface IFactory {
    function operator() external view returns (address);
    function paused() external view returns (bool);
}
