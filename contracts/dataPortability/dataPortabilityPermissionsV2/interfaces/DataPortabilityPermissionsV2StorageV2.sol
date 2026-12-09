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
    /// @dev True after the grantor revoked the slot (direct `revokePermission`,
    ///      a grantor-signed `revokePermissionWithSignature`, or a grantor
    ///      registration that is already expired when it lands). While true, a
    ///      delegate (personal server) signature cannot write or revoke the
    ///      slot; only a grantor-authorized write of an active grant clears
    ///      it. Defaults to false for every slot written before this upgrade.
    mapping(bytes32 id => bool) internal _revokedByGrantor;

    /// @dev The grantor's version floor: the slot's grantVersion right after
    ///      its last grantor-authorized write (grantor grant, direct or
    ///      signed; grantor revoke, direct or signed). A grantor-signed
    ///      revocation must be above THIS, not above the stored version, so
    ///      delegate writes cannot make it stale. Meaningful only once
    ///      `_grantorFloorSet[id]` is true (see below).
    mapping(bytes32 id => uint256) internal _grantorVersion;

    /// @dev False for a slot untouched since this upgrade: its history (any
    ///      version written before v3) counts as grantor-authorized, so the
    ///      floor is the stored version. The first write after the upgrade
    ///      sets it to true and seeds `_grantorVersion` with the version the
    ///      slot had before that write. Without this, a revocation the
    ///      gateway stored but never sent could land on a slot the user has
    ///      since re-granted.
    mapping(bytes32 id => bool) internal _grantorFloorSet;
}
