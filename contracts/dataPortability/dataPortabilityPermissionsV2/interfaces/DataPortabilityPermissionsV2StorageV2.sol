// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "./DataPortabilityPermissionsV2StorageV1.sol";

/**
 * @title Storage for DataPortabilityPermissionsV2, version 2
 * @notice Appends to DataPortabilityPermissionsV2StorageV1; never reorder or
 *         remove a field. For a later upgrade, create StorageV3 that inherits
 *         this contract.
 */
abstract contract DataPortabilityPermissionsV2StorageV2 is DataPortabilityPermissionsV2StorageV1 {
    /// @dev True after the grantor revoked the slot (direct `revokePermission`
    ///      or a grantor-signed `revokePermissionWithSignature`). While true,
    ///      a delegate (personal server) signature cannot write the slot; only
    ///      a new grantor-authorized write clears it. Defaults to false for
    ///      every slot written before this upgrade.
    mapping(bytes32 id => bool) internal _revokedByGrantor;

    /// @dev The slot's grantVersion right after its last grantor-authorized
    ///      write (grantor grant, direct or signed; grantor revoke, direct
    ///      or signed). A grantor-signed revocation must be above THIS, not
    ///      above the stored version, so delegate writes cannot make it
    ///      stale. 0 for slots no grantor-authorized write touched since
    ///      this upgrade.
    mapping(bytes32 id => uint256) internal _grantorVersion;
}
