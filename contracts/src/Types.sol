// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @notice One perp market a token trades. `perp` is the index the HyperCore precompiles use:
/// the plain index on the main dex, dex * 10000 + index on a HIP-3 dex (xyz:NVDA = 10002).
struct Market {
    uint32 perp;
    bool long;
    uint8 leverage;
    uint8 share; // percent of new trading money meant for this market; the bot follows it, all shares make 100
}

/// @notice How the bot runs a token's positions. The contracts fix it and publish it, but do not enforce it.
struct Strategy {
    uint8 reserve; // percent of new trading money held back for dips, at most 50
    uint8 takeProfitSize; // percent of a position sold each time
    uint16 takeProfitAt; // its gain since the last sale, in percent of the money behind it
    uint8 dipBuys; // steps the reserve is spent in, on the way to liquidation
    uint8 dipMode; // 0 adds margin, 1 buys more in the first half and adds margin in the second, 2 buys more
}

/// @notice Everything a token's vaults are bound to. Both vault addresses are derived from its hash,
/// so nobody can put a vault with other terms at an address a creator already points fees to.
struct Config {
    address creator;
    address token;
    uint16 creatorBps; // the creator's own share of fees, at most 90%. What PERPSLY and they leave is for trading
    Market[] markets;
    Strategy strategy;
    bytes32 salt;
}

interface IFactory {
    function operator() external view returns (address);
    function paused() external view returns (bool);
    function silent() external view returns (bool);
    function burner() external view returns (address);
    function route() external view returns (address);
}
