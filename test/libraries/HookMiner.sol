// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

library HookMiner {
    /// @notice Mines a CREATE2 salt whose resulting hook address has low 14 bits matching `flags`.
    ///         Uses in-place memory hashing so memory never expands quadratically when optimizer is disabled.
    function find(
        address deployer,
        uint160 flags,
        bytes memory creationCode,
        bytes memory constructorArgs
    ) internal pure returns (address hookAddress, bytes32 salt) {
        bytes32 bytecodeHash = keccak256(abi.encodePacked(creationCode, constructorArgs));

        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(0x40, add(ptr, 96))
            // Layout at ptr..ptr+85:
            //   ptr + 11 : 0xff (1 byte) + deployer (20 bytes) => single 32-byte word at ptr
            //   ptr + 32 : salt (32 bytes)
            //   ptr + 64 : bytecodeHash (32 bytes)
            // Hash range: ptr + 11 for length 85 bytes (1 + 20 + 32 + 32)
            mstore(ptr, or(shl(160, 0xff), and(deployer, 0xffffffffffffffffffffffffffffffffffffffff)))
            mstore(add(ptr, 64), bytecodeHash)

            for { let i := 0 } lt(i, 10000000) { i := add(i, 1) } {
                mstore(add(ptr, 32), i)
                let h := keccak256(add(ptr, 11), 85)
                if eq(and(h, 0x3FFF), flags) {
                    hookAddress := and(h, 0xffffffffffffffffffffffffffffffffffffffff)
                    salt := i
                    break
                }
            }
        }

        require(hookAddress != address(0) && (uint160(hookAddress) & 0x3FFF == flags), "HookMiner: Could not find salt");
    }
}
