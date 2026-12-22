// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @dev Rehearsal only. Answers any call with what was stored for exactly that calldata.
contract FakeAnswers {
    mapping(bytes32 => bytes) answers;

    function set(bytes calldata q, bytes calldata a) external {
        answers[keccak256(q)] = a;
    }

    fallback(bytes calldata q) external payable returns (bytes memory a) {
        a = answers[keccak256(q)];
        require(a.length != 0, "no answer");
    }
}

/// @dev Rehearsal only. Emits what Elysium's bridge would emit.
contract FakeArbSys {
    uint256 n;

    event L2ToL1Tx(
        address caller,
        address indexed destination,
        uint256 indexed hash,
        uint256 indexed position,
        uint256 arbBlockNum,
        uint256 ethBlockNum,
        uint256 timestamp,
        uint256 callvalue,
        bytes data
    );

    function withdrawEth(address to) external payable returns (uint256) {
        emit L2ToL1Tx(msg.sender, to, 1, n, block.number, block.number, block.timestamp, msg.value, "");
        return n++;
    }
}
