// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "./interfaces/DataPortabilityPermissionsV2StorageV2.sol";

/**
 * @title DataPortabilityPermissionsV2Implementation
 * @notice New-shape permission registry. UUPS upgradeable. One upsertable
 *         permission per (grantor, grantee); expiry is enforced via
 *         `expiresAt`. The grantor can always revoke, directly
 *         (`revokePermission`) or by a signature any relayer submits
 *         (`revokePermissionWithSignature`). After a grantor revocation only a
 *         new grantor-authorized write can re-activate the slot.
 */
contract DataPortabilityPermissionsV2Implementation is
    UUPSUpgradeable,
    PausableUpgradeable,
    AccessControlUpgradeable,
    EIP712Upgradeable,
    DataPortabilityPermissionsV2StorageV2
{
    using ECDSA for bytes32;

    string private constant SIGNING_DOMAIN = "Vana Data Portability";
    string private constant SIGNATURE_VERSION = "1";

    /// @inheritdoc IDataPortabilityPermissionsV2
    uint256 public constant override MAX_GRANT_VERSION_STEP = 2 ** 64;

    /// @inheritdoc IDataPortabilityPermissionsV2
    /// @dev Mainnet grants peak at 20 scopes (99.7% have one).
    uint256 public constant override MAX_SCOPES = 64;

    /// @inheritdoc IDataPortabilityPermissionsV2
    /// @dev Mainnet scope names peak at 37 bytes.
    uint256 public constant override MAX_SCOPE_LENGTH = 128;

    bytes32 public constant override GRANT_REGISTRATION_TYPEHASH =
        keccak256(
            "GrantRegistration(address grantorAddress,bytes32 granteeId,string[] scopes,uint256 grantVersion,uint256 expiresAt)"
        );

    /// @inheritdoc IDataPortabilityPermissionsV2
    /// @dev Same type the gateway already verifies for DELETE /v1/grants/:id
    ///      (data-gateway lib/eip712.ts GRANT_REVOCATION_TYPES), so a signature
    ///      a client already produces can be relayed on chain unchanged.
    bytes32 public constant override GRANT_REVOCATION_TYPEHASH =
        keccak256("GrantRevocation(address grantorAddress,bytes32 grantId,uint256 grantVersion)");

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address ownerAddress) external initializer {
        if (ownerAddress == address(0)) revert ZeroAddress();

        __AccessControl_init();
        __UUPSUpgradeable_init();
        __Pausable_init();
        __EIP712_init(SIGNING_DOMAIN, SIGNATURE_VERSION);

        _grantRole(DEFAULT_ADMIN_ROLE, ownerAddress);
    }

    function _authorizeUpgrade(address newImplementation) internal virtual override onlyRole(DEFAULT_ADMIN_ROLE) {}

    /// @dev 2: grantVersion step cap (Hashlock L-01) + grantor-only
    ///      `revokePermission`.
    ///      3: `revokePermissionWithSignature` (relayed GrantRevocation) and
    ///      the grantor-revocation lock on delegate writes.
    function version() external pure virtual override returns (uint256) {
        return 3;
    }

    // ====================== Admin ======================

    function pause() external override onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external override onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function setDataPortabilityServers(address newDataPortabilityServers)
        external
        override
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (newDataPortabilityServers == address(0)) revert ZeroAddress();
        address previous = address(dataPortabilityServers);
        dataPortabilityServers = IDataPortabilityServersV2(newDataPortabilityServers);
        emit DataPortabilityServersUpdated(previous, newDataPortabilityServers);
    }

    // ====================== Views ======================

    function permissions(bytes32 id) external view override returns (Permission memory) {
        return _permissions[id];
    }

    function isActive(bytes32 id) external view override returns (bool) {
        Permission storage p = _permissions[id];
        if (p.grantorAddress == address(0)) return false;
        if (p.expiresAt == 0) return true;
        return block.timestamp <= p.expiresAt;
    }

    function revokedByGrantor(bytes32 id) external view override returns (bool) {
        return _revokedByGrantor[id];
    }

    function grantorVersion(bytes32 id) external view override returns (uint256) {
        return _grantorFloor(id);
    }

    function domainSeparator() public view override returns (bytes32) {
        return _domainSeparatorV4();
    }

    function grantId(address grantorAddress, bytes32 granteeId) public view override returns (bytes32) {
        return _computeGrantId(grantorAddress, granteeId);
    }

    // ====================== Registration ======================

    function addPermission(AddPermissionInput calldata input)
        external
        override
        whenNotPaused
        returns (bytes32)
    {
        if (input.grantorAddress != msg.sender) revert GrantorMismatch(input.grantorAddress, msg.sender);
        bytes32 id = _addPermission(input);
        _grantorWrote(id, input.expiresAt, input.grantVersion);
        return id;
    }

    function addPermissionWithSignature(AddPermissionInput calldata input, bytes calldata signature)
        external
        override
        whenNotPaused
        returns (bytes32)
    {
        bytes32 digest = _hashTypedDataV4(
            keccak256(
                abi.encode(
                    GRANT_REGISTRATION_TYPEHASH,
                    input.grantorAddress,
                    input.granteeId,
                    _hashScopes(input.scopes),
                    input.grantVersion,
                    input.expiresAt
                )
            )
        );

        address signer = ECDSA.recover(digest, signature);

        // Two accepted authorities, in order:
        //   1. Grantor self-signed — original V2 behavior.
        //   2. Delegate — a personal server currently registered to the grantor
        //      in `dataPortabilityServers`. Same trust model as
        //      DataRegistryV2.recordDataAccess: revocation in the servers
        //      registry immediately removes signing authority.
        // If the servers registry is unset, only path 1 is accepted; behavior
        // matches the pre-upgrade contract exactly.
        bool isGrantor = signer == input.grantorAddress;
        bool isDelegate = !isGrantor
            && address(dataPortabilityServers) != address(0)
            && _isTrustedServer(input.grantorAddress, signer);
        if (!isGrantor && !isDelegate) revert GrantorMismatch(input.grantorAddress, signer);

        // No nonce check here — `grantVersion` monotonicity in `_addPermission`
        // gives replay + rollback protection per (grantor, grantee) slot.
        bytes32 id = _computeGrantId(input.grantorAddress, input.granteeId);
        if (isDelegate) {
            // After the grantor revoked the slot, a delegate cannot write it
            // again, not even a narrowing write: only a new grantor
            // signature (or direct call) re-grants the pair.
            if (_revokedByGrantor[id]) revert RevokedByGrantor(id);
        }

        _addPermission(input);
        if (isDelegate) {
            emit PermissionSignedByDelegate(id, input.grantorAddress, signer);
        } else {
            _grantorWrote(id, input.expiresAt, input.grantVersion);
        }
        return id;
    }

    // ====================== Revocation ======================

    /// @inheritdoc IDataPortabilityPermissionsV2
    /// @dev Deliberately not `whenNotPaused`: revocation only ever narrows
    ///      access, and a pause is exactly when a grantor may need it.
    function revokePermission(bytes32 id) external override returns (uint256 newGrantVersion) {
        Permission storage p = _permissions[id];
        address grantorAddress = p.grantorAddress;
        if (grantorAddress == address(0)) revert PermissionNotFound(id);
        // Direct call: the stored grantor is the only authority, whoever
        // (grantor or delegate) wrote the record.
        if (grantorAddress != msg.sender) revert GrantorMismatch(grantorAddress, msg.sender);

        newGrantVersion = _revoke(id, p, p.grantVersion, true);
    }

    /// @inheritdoc IDataPortabilityPermissionsV2
    /// @dev Not `whenNotPaused`, for the same reason as `revokePermission`.
    function revokePermissionWithSignature(RevokePermissionInput calldata input, bytes calldata signature)
        external
        override
        returns (uint256 newGrantVersion)
    {
        bytes32 digest = _hashTypedDataV4(
            keccak256(abi.encode(GRANT_REVOCATION_TYPEHASH, input.grantorAddress, input.grantId, input.grantVersion))
        );
        address signer = ECDSA.recover(digest, signature);

        Permission storage p = _permissions[input.grantId];
        address grantorAddress = p.grantorAddress;
        if (grantorAddress == address(0)) revert PermissionNotFound(input.grantId);
        // The signed grantorAddress must be the stored one: a signature for
        // another grantor's slot id cannot be pointed at this slot.
        if (input.grantorAddress != grantorAddress) revert GrantorMismatch(grantorAddress, input.grantorAddress);

        bool isGrantor = signer == grantorAddress;
        bool isDelegate = !isGrantor
            && address(dataPortabilityServers) != address(0)
            && _isTrustedServer(grantorAddress, signer);
        if (!isGrantor && !isDelegate) revert GrantorMismatch(grantorAddress, signer);

        uint256 current = p.grantVersion;
        uint256 v = input.grantVersion;
        if (isGrantor) {
            // Replay + liveness. The grantor's revocation is checked against
            // the grantor's floor (`_grantorFloor`), not the stored version: a
            // registered server writing the slot after the upgrade (even
            // pre-emptively, at a high version) cannot make the grantor's
            // signature stale. Versions written before the upgrade count as
            // the grantor's, so a server write made BEFORE it can.
            // Spent once it lands (the jump moves the floor above it);
            // an older revocation cannot undo a later grantor re-grant.
            // Upper bound keeps a signature from burning the version space.
            uint256 floor = _grantorFloor(input.grantId);
            if (v <= floor) revert InvalidGrantVersion(floor, v);
            if (v > current && v - current > MAX_GRANT_VERSION_STEP) revert InvalidGrantVersion(current, v);
        } else {
            // A server cannot revoke a grantor-locked slot: its revocation
            // would only move the version and kill the grantor's pending
            // re-grant signature.
            if (_revokedByGrantor[input.grantId]) revert RevokedByGrantor(input.grantId);
            // Same nonce window as GrantRegistration.
            if (v <= current || v - current > MAX_GRANT_VERSION_STEP) {
                revert InvalidGrantVersion(current, v);
            }
        }

        // Jump from whichever is higher: a grantor revocation may be signed
        // below a version a server wrote later.
        newGrantVersion = _revoke(input.grantId, p, v > current ? v : current, isGrantor);
        if (isDelegate) emit PermissionSignedByDelegate(input.grantId, grantorAddress, signer);
    }

    // ====================== Internals ======================

    /// @dev See `_grantorFloorSet`: an untouched pre-upgrade slot's floor is
    ///      its stored version.
    function _grantorFloor(bytes32 id) internal view returns (uint256) {
        return _grantorFloorSet[id] ? _grantorVersion[id] : _permissions[id].grantVersion;
    }

    /// @dev Before any write: the first write after the upgrade freezes the
    ///      pre-upgrade history into the floor.
    function _seedGrantorFloor(bytes32 id, uint256 storedBeforeWrite) internal {
        if (!_grantorFloorSet[id]) {
            _grantorFloorSet[id] = true;
            _grantorVersion[id] = storedBeforeWrite;
        }
    }

    /// @dev After a grantor-authorized registration (direct or relayed).
    ///      An active grant lifts the lock. A grant that is already expired
    ///      when it lands is a revocation in the legacy form (an upsert with
    ///      a past expiry), so it sets the lock. This fails closed: a
    ///      time-limited grant relayed after its expiry also locks the slot,
    ///      and the grantor must sign again to re-grant through a server.
    ///      Not locking it would let anyone holding an expired grantor
    ///      signature raise the floor, cancel a pending signed revoke and
    ///      leave the slot open to the server.
    ///      `expiresAt == block.timestamp` counts as expired: the slot is
    ///      inactive from the next second on.
    function _grantorWrote(bytes32 id, uint256 expiresAt, uint256 newVersion) internal {
        _revokedByGrantor[id] = expiresAt != 0 && expiresAt <= block.timestamp;
        _grantorVersion[id] = newVersion;
    }

    /// @dev Shared revoke step. `base` is the version to jump from: the
    ///      stored one for a direct revoke; max(stored, signed) for a signed
    ///      revoke.
    ///
    ///      New version = base + STEP + r, with r an unpredictable 128-bit
    ///      offset. Why both parts:
    ///        - + STEP: before the revoke `_addPermission` accepts only
    ///          (stored, stored + STEP], so every registration signature that
    ///          could land before it is dead after it (queued grantor
    ///          updates, anything a delegate signed).
    ///        - + r: a registration signed in advance at a FAR version
    ///          (above stored + STEP, so not landable yet) would otherwise
    ///          become landable exactly one jump later and silently undo the
    ///          revoke. With r unknown at signing time, a signature lands
    ///          after the revoke with probability about 2^64 / 2^128.
    ///      r mixes block data the signer of a pre-signed registration
    ///      cannot know in advance. It is NOT secret at execution time: a
    ///      relayer that picks the block can compute it, so its strength is
    ///      the ~2^64 block/base choices such a relayer must try per far
    ///      signature it holds (fewer with many far signatures), not 2^128.
    ///      Readers take the new version from the event
    ///      or `permissions(id)`, never compute it. Saturates at
    ///      type(uint256).max (the slot then stays revoked for good); at
    ///      2^128 + 2^64 per grantor revoke that takes ~2^127 revokes.
    ///
    ///      `byGrantor` sets the lock that keeps delegates out until the
    ///      grantor writes again, and records the grantor's version.
    function _revoke(bytes32 id, Permission storage p, uint256 base, bool byGrantor)
        internal
        returns (uint256 newGrantVersion)
    {
        uint256 r = uint256(
            keccak256(abi.encode(id, base, block.number, block.timestamp, block.prevrandao, blockhash(block.number - 1)))
        ) >> 128;
        uint256 jump = MAX_GRANT_VERSION_STEP + r;
        newGrantVersion = base > type(uint256).max - jump ? type(uint256).max : base + jump;
        // Strictly in the past so `isActive` is false from this block on
        // (`isActive` treats `block.timestamp == expiresAt` as still active),
        // and never 0, which would mean perpetual.
        uint256 expiresAt = block.timestamp - 1;

        _seedGrantorFloor(id, p.grantVersion);
        p.grantVersion = newGrantVersion;
        p.expiresAt = expiresAt;
        if (byGrantor) {
            _revokedByGrantor[id] = true;
            _grantorVersion[id] = newGrantVersion;
        }

        // PermissionSet keeps indexers that rebuild state from it correct;
        // PermissionRevoked tells them why the version jumped.
        emit PermissionSet(id, p.grantorAddress, p.granteeId, p.scopes, newGrantVersion, expiresAt);
        emit PermissionRevoked(id, p.grantorAddress, p.granteeId, newGrantVersion);
    }

    function _addPermission(AddPermissionInput calldata input) internal returns (bytes32) {
        if (input.grantorAddress == address(0)) revert ZeroAddress();
        if (input.granteeId == bytes32(0)) revert ZeroGranteeId();
        _validateScopes(input.scopes);
        // expiresAt == 0 is allowed and means perpetual.

        bytes32 id = _computeGrantId(input.grantorAddress, input.granteeId);
        Permission storage p = _permissions[id];

        // `grantVersion` acts as a per-grant monotonic nonce: every update must
        // be strictly larger than the stored value. First write has stored = 0,
        // so any input >= 1 passes. Prevents replay and rollback in one check.
        //
        // The step is capped at MAX_GRANT_VERSION_STEP so no signer -- in
        // particular a compromised delegate -- can jump to type(uint256).max
        // and lock the slot against every later update or revocation
        // (Hashlock 6th audit, L-01): reaching it now takes ~2^192 writes.
        // Gaps below the cap stay valid on purpose: the gateway accepts any
        // higher client-chosen version and only submits a grant's latest
        // version on-chain, so consecutive (+1) versions cannot be required.
        if (
            input.grantVersion <= p.grantVersion ||
            input.grantVersion - p.grantVersion > MAX_GRANT_VERSION_STEP
        ) {
            revert InvalidGrantVersion(p.grantVersion, input.grantVersion);
        }

        _seedGrantorFloor(id, p.grantVersion);
        p.grantorAddress = input.grantorAddress;
        p.granteeId = input.granteeId;
        p.grantVersion = input.grantVersion;
        p.expiresAt = input.expiresAt;

        // Upsert: reset the existing scopes array before writing the new entries.
        delete p.scopes;
        uint256 sLen = input.scopes.length;
        for (uint256 i = 0; i < sLen; ) {
            p.scopes.push(input.scopes[i]);
            unchecked {
                ++i;
            }
        }

        emit PermissionSet(
            id,
            input.grantorAddress,
            input.granteeId,
            input.scopes,
            input.grantVersion,
            input.expiresAt
        );
        return id;
    }

    /// @dev Non-empty, at most MAX_SCOPES entries, each 1..MAX_SCOPE_LENGTH
    ///      bytes, no duplicates (Hashlock Q-05). The pairwise check is
    ///      O(n^2) over hashes, bounded by MAX_SCOPES.
    function _validateScopes(string[] calldata scopes) internal pure {
        uint256 n = scopes.length;
        if (n == 0) revert EmptyScopes();
        if (n > MAX_SCOPES) revert TooManyScopes(n, MAX_SCOPES);

        bytes32[] memory hashes = new bytes32[](n);
        for (uint256 i = 0; i < n; ) {
            uint256 len = bytes(scopes[i]).length;
            if (len == 0 || len > MAX_SCOPE_LENGTH) revert InvalidScopeLength(i, len);
            bytes32 h = keccak256(bytes(scopes[i]));
            for (uint256 j = 0; j < i; ) {
                if (hashes[j] == h) revert DuplicateScope(i, scopes[i]);
                unchecked {
                    ++j;
                }
            }
            hashes[i] = h;
            unchecked {
                ++i;
            }
        }
    }

    function _computeGrantId(address grantorAddress, bytes32 granteeId) internal view returns (bytes32) {
        return keccak256(abi.encode(domainSeparator(), grantorAddress, granteeId));
    }

    /// @dev Mirrors DataRegistryV2._isTrustedServer: a personal server is
    ///      currently trusted by `ownerAddress` iff it has an active (non-
    ///      revoked) registration whose stored owner matches. In V2 a server
    ///      address has at most one active owner at a time.
    function _isTrustedServer(address ownerAddress, address server) internal view returns (bool) {
        bytes32 sId = dataPortabilityServers.activeServerId(server);
        if (sId == bytes32(0)) return false;
        IDataPortabilityServersV2.ServerInfo memory info = dataPortabilityServers.getServer(sId);
        return info.ownerAddress == ownerAddress;
    }

    /// @dev Canonical EIP-712 hash of a `string[]`: hash each string, then
    ///      keccak256 the concatenation of those hashes.
    function _hashScopes(string[] calldata scopes) internal pure returns (bytes32) {
        uint256 len = scopes.length;
        bytes32[] memory hashes = new bytes32[](len);
        for (uint256 i = 0; i < len; ) {
            hashes[i] = keccak256(bytes(scopes[i]));
            unchecked {
                ++i;
            }
        }
        return keccak256(abi.encodePacked(hashes));
    }
}
