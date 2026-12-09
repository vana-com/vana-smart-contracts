// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "../../dataPortabilityServersV2/interfaces/IDataPortabilityServersV2.sol";

/**
 * @title IDataPortabilityPermissionsV2
 * @author Vana Network
 * @notice Registry of data-access permissions, content-addressed by a
 *         deterministic id derived from (domain, grantor, grantee):
 *
 *           grantId = keccak256(abi.encode(domainSeparator(), grantorAddress, granteeId))
 *
 *         where `domainSeparator()` is the EIP-712 domain separator returned
 *         by OpenZeppelin's `_domainSeparatorV4`:
 *
 *           domainSeparator = keccak256(abi.encode(
 *             keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
 *             keccak256("Vana Data Portability"),
 *             keccak256("1"),
 *             chainId,
 *             address(this)
 *           ))
 *
 *         The same domain separator is used for both the `addPermissionWithSignature`
 *         EIP-712 signature and the content-addressed `grantId`. Off-chain code
 *         that constructs the standard EIP-712 domain (e.g. viem's `hashDomain`)
 *         produces the same value.
 *
 *         Each Permission records:
 *           - grantorAddress: address that granted the permission
 *           - granteeId: opaque bytes32 identifier of the grantee
 *           - scopes: free-form scope strings agreed off-chain
 *           - grantVersion: schema/format version of this grant
 *           - expiresAt: unix timestamp after which the grant is invalid;
 *             `0` means perpetual
 *
 *         Semantics: each (grantor, grantee) pair has exactly one slot.
 *         Re-registration by the same grantor for the same grantee OVERWRITES
 *         the existing permission (upsert).
 *
 *         Replay & rollback protection: `grantVersion` doubles as a monotonic
 *         per-grant nonce. Every update must use a strictly larger
 *         `grantVersion` than the currently stored one — so signatures can't
 *         be replayed, and updates can't roll back the grant. First write
 *         requires `grantVersion >= 1`. Each step may be at most
 *         `MAX_GRANT_VERSION_STEP` (2^64): gaps are allowed, but no signer can
 *         jump to the terminal value and freeze the slot.
 *
 *         Two registration paths:
 *           - `addPermission`: direct call by the grantor (msg.sender)
 *           - `addPermissionWithSignature`: any submitter; the grantor's EIP-712
 *             signature authorizes the action
 *
 *         Revocation: the grantor calls `revokePermission(id)` directly, or
 *         signs a `GrantRevocation` that anyone submits through
 *         `revokePermissionWithSignature`. Both set a past `expiresAt` and
 *         raise `grantVersion` by `MAX_GRANT_VERSION_STEP` plus an
 *         unpredictable 128-bit offset, which invalidates every registration
 *         signature that could still be submitted for the slot, including
 *         one signed in advance at a far version. Read the new version from
 *         `PermissionRevoked` or `permissions(id)`. A grantor revocation also sets
 *         `revokedByGrantor(id)`: from then on a delegate (personal server)
 *         signature cannot write the slot, even while that server is still
 *         registered. Only a new grantor-authorized write (direct, or
 *         grantor-signed) of an ACTIVE grant re-activates it and lifts the
 *         lock. Re-issue with
 *         `grantVersion = stored + 1` (or any value within the step).
 *         A grantor-signed revocation is checked against the grantor's
 *         floor (`grantorVersion(id)`), so a server writing the slot after
 *         the upgrade cannot make it stale. A trusted personal server may also sign a
 *         `GrantRevocation` for an unlocked slot; that revokes it but does
 *         not set the lock. A grantor upsert (direct or relayed) whose
 *         `expiresAt` has passed when it lands still works too: it sets the
 *         lock, but only invalidates signed updates at or below the version
 *         it uses (no step jump).
 *
 * @custom:security-contact security@vana.org
 */
interface IDataPortabilityPermissionsV2 {
    /// @notice On-chain permission record.
    struct Permission {
        address grantorAddress;
        bytes32 granteeId;
        string[] scopes;
        uint256 grantVersion;
        uint256 expiresAt;
    }

    /// @notice Caller-supplied input for registering a permission. Field order
    ///         matches the EIP-712 `GrantRegistration` type — see
    ///         `GRANT_REGISTRATION_TYPEHASH`.
    /// @dev `grantorAddress` is included in the signed payload (wallets display
    ///      it; the contract verifies that the recovered signer matches it).
    struct AddPermissionInput {
        address grantorAddress;
        bytes32 granteeId;
        string[] scopes;
        uint256 grantVersion;
        uint256 expiresAt;
    }

    /// @notice Caller-supplied input for `revokePermissionWithSignature`.
    ///         Field order matches the EIP-712 `GrantRevocation` type — see
    ///         `GRANT_REVOCATION_TYPEHASH`.
    struct RevokePermissionInput {
        address grantorAddress;
        bytes32 grantId;
        uint256 grantVersion;
    }

    // ====================== Errors ======================

    error ZeroAddress();
    error ZeroGranteeId();
    error EmptyScopes();
    /// @dev More than `MAX_SCOPES` scopes in one permission.
    error TooManyScopes(uint256 count, uint256 max);
    /// @dev `scopes[index]` is empty or longer than `MAX_SCOPE_LENGTH` bytes.
    error InvalidScopeLength(uint256 index, uint256 length);
    /// @dev `scopes[index]` repeats an earlier entry.
    error DuplicateScope(uint256 index, string scope);
    /// @dev Reverts when `providedVersion <= currentVersion` or
    ///      `providedVersion > currentVersion + MAX_GRANT_VERSION_STEP`. For
    ///      the first write, `currentVersion` is 0 so `providedVersion` must be
    ///      in [1, 2^64].
    error InvalidGrantVersion(uint256 currentVersion, uint256 providedVersion);
    /// @dev No longer raised: `ECDSA.recover` reverts with `ECDSAInvalidSignature*`
    ///      on a malformed signature and never returns address(0). Kept so
    ///      existing client ABIs still decode it.
    error InvalidSignature();
    /// @dev Reverts when the claimed `grantorAddress` does not match the
    ///      actual authority (msg.sender for direct calls, recovered signer
    ///      for signature-based calls). Also raised on the signature path when
    ///      the recovered signer is neither the grantor nor a personal server
    ///      currently trusted by the grantor.
    error GrantorMismatch(address claimed, address actual);
    /// @dev `revokePermission` on an id that was never written.
    error PermissionNotFound(bytes32 id);
    /// @dev A delegate (personal server) signature tried to write (register
    ///      or revoke) a slot the grantor revoked. Only a grantor-authorized
    ///      write can re-grant it.
    error RevokedByGrantor(bytes32 id);

    // ====================== Events ======================

    /// @notice Emitted when a permission is created OR updated (upsert).
    /// @dev Indexers can distinguish "new" from "update" by tracking whether the id
    ///      has been seen before in this event stream.
    event PermissionSet(
        bytes32 indexed id,
        address indexed grantorAddress,
        bytes32 indexed granteeId,
        string[] scopes,
        uint256 grantVersion,
        uint256 expiresAt
    );

    /// @notice Emitted alongside `PermissionSet` when the EIP-712 signature was
    ///         produced by a delegate (personal server currently trusted by the
    ///         grantor) rather than the grantor itself. Not emitted on direct
    ///         calls or grantor-self-signed calls.
    event PermissionSignedByDelegate(
        bytes32 indexed id,
        address indexed grantorAddress,
        address indexed delegate
    );

    /// @notice Emitted by `revokePermission` and `revokePermissionWithSignature`,
    ///         after the `PermissionSet` that records the new state (past
    ///         `expiresAt`, version raised by `MAX_GRANT_VERSION_STEP` plus an
    ///         unpredictable offset). Off-chain systems that track the
    ///         slot's version must pick up `grantVersion` from here: the next
    ///         write must be above it.
    event PermissionRevoked(
        bytes32 indexed id,
        address indexed grantorAddress,
        bytes32 indexed granteeId,
        uint256 grantVersion
    );

    /// @notice Emitted when the admin updates the cross-referenced
    ///         DataPortabilityServersV2 contract.
    event DataPortabilityServersUpdated(address indexed previous, address indexed current);

    // ====================== Views ======================

    function version() external pure returns (uint256);

    function permissions(bytes32 id) external view returns (Permission memory);

    /// @notice Returns true if the permission exists and has not expired.
    function isActive(bytes32 id) external view returns (bool);

    /// @notice The EIP-712 typehash used by `addPermissionWithSignature`.
    ///         Type: GrantRegistration(address grantorAddress,bytes32 granteeId,
    ///         string[] scopes,uint256 grantVersion,uint256 expiresAt)
    function GRANT_REGISTRATION_TYPEHASH() external view returns (bytes32);

    /// @notice The EIP-712 typehash used by `revokePermissionWithSignature`.
    ///         Type: GrantRevocation(address grantorAddress,bytes32 grantId,
    ///         uint256 grantVersion)
    function GRANT_REVOCATION_TYPEHASH() external view returns (bytes32);

    /// @notice True after the grantor revoked `id` (including a grantor write
    ///         with a past `expiresAt`) and has not written an active grant
    ///         since. While true, delegate signatures cannot write the slot.
    function revokedByGrantor(bytes32 id) external view returns (bool);

    /// @notice The grantor's version floor: the slot's version right after
    ///         its last grantor-authorized write; for a slot untouched since
    ///         the v3 upgrade, its stored version. A grantor-signed
    ///         revocation must be signed above it.
    function grantorVersion(bytes32 id) external view returns (uint256);

    /// @notice EIP-712 domain separator. Used both as the signing-domain for
    ///         `addPermissionWithSignature` and as the namespace tag baked into
    ///         every `grantId`. Computed from the standard EIP-712 fields
    ///         (name, version, chainId, verifyingContract).
    function domainSeparator() external view returns (bytes32);

    /// @notice Deterministic id for a (grantor, grantee) pair.
    function grantId(address grantorAddress, bytes32 granteeId) external view returns (bytes32);

    /// @notice Cross-referenced personal-servers registry used by
    ///         `addPermissionWithSignature` for delegated signing. If unset,
    ///         only grantor-self-signed signatures are accepted.
    function dataPortabilityServers() external view returns (IDataPortabilityServersV2);

    // ====================== Admin ======================

    function pause() external;

    function unpause() external;

    /// @notice Set or update the DataPortabilityServersV2 contract used to
    ///         resolve trusted personal servers for delegated signing.
    function setDataPortabilityServers(address newDataPortabilityServers) external;

    // ====================== Registration ======================

    /// @notice Largest allowed increase of `grantVersion` in one write
    ///         (2^64). Off-chain intake should reject signed versions above
    ///         `stored + MAX_GRANT_VERSION_STEP`, or they will revert on-chain.
    function MAX_GRANT_VERSION_STEP() external view returns (uint256);

    /// @notice Largest number of scopes in one permission (64). Bounds the
    ///         gas of every write and of reading the record back. Off-chain
    ///         intake should apply the same limit before the grantor signs.
    function MAX_SCOPES() external view returns (uint256);

    /// @notice Largest byte length of a single scope (128). Scopes must also
    ///         be non-empty and unique within a permission.
    function MAX_SCOPE_LENGTH() external view returns (uint256);

    /// @notice Create or update a permission. `msg.sender` becomes the grantor.
    /// @return id The deterministic grant id.
    function addPermission(AddPermissionInput calldata input) external returns (bytes32 id);

    /// @notice Create or update a permission on behalf of the EIP-712 signer.
    ///         The submitter (msg.sender) pays gas; authority comes from the signature.
    /// @dev Accepts a signature from EITHER:
    ///         (a) the grantor itself, OR
    ///         (b) a personal server currently registered to the grantor in the
    ///             configured `dataPortabilityServers` registry — server-as-delegate.
    ///      If the servers registry is unset (zero address), only (a) is accepted.
    ///      In case (b), `PermissionSignedByDelegate` is emitted alongside the
    ///      standard `PermissionSet`. Trust is determined at execution time:
    ///      revoking the server before submission causes this call to revert
    ///      with `GrantorMismatch`.
    /// @param input The permission data. `grantVersion` must be strictly greater
    ///        than the currently stored version for this (grantor, grantee) pair,
    ///        which doubles as nonce and rollback protection.
    /// @param signature EIP-712 signature over `input` by the grantor OR by a
    ///        currently-trusted personal server for the grantor.
    /// @return id The deterministic grant id.
    function addPermissionWithSignature(
        AddPermissionInput calldata input,
        bytes calldata signature
    ) external returns (bytes32 id);

    // ====================== Revocation ======================

    /// @notice Revoke a permission. Callable only by its grantor, directly
    ///         (no signature path, no delegate), and also while paused.
    ///         Works on any record, including one a delegate wrote with
    ///         `expiresAt = 0`. Afterwards `isActive(id)` is false, every
    ///         signature that could previously be submitted for the slot is
    ///         dead, and the grantor can re-issue with a version above the
    ///         returned one.
    /// @return newGrantVersion The stored version after revocation:
    ///         `previous + MAX_GRANT_VERSION_STEP + r` (r < 2^128,
    ///         unpredictable), saturating at type(uint256).max.
    function revokePermission(bytes32 id) external returns (uint256 newGrantVersion);

    /// @notice Revoke a permission with a `GrantRevocation` EIP-712 signature;
    ///         anyone may submit it and pay the gas. Works while paused.
    /// @dev Accepts a signature from the stored grantor, or from a personal
    ///      server currently trusted by the grantor in
    ///      `dataPortabilityServers`. A grantor signature sets
    ///      `revokedByGrantor(id)`; a delegate signature does not, and also
    ///      emits `PermissionSignedByDelegate`.
    ///      `grantVersion` is a nonce. Grantor signer: above
    ///      `grantorVersion(id)` and at most stored + MAX_GRANT_VERSION_STEP.
    ///      Delegate signer: in (stored, stored + MAX_GRANT_VERSION_STEP], and
    ///      reverts `RevokedByGrantor` on a grantor-locked slot. The stored
    ///      version becomes max(stored, grantVersion) + MAX_GRANT_VERSION_STEP
    ///      + r (r < 2^128, unpredictable; saturating).
    ///      Reverts `PermissionNotFound` for a slot never written: a revoke
    ///      must follow the registration it revokes.
    /// @return newGrantVersion The stored version after revocation.
    function revokePermissionWithSignature(
        RevokePermissionInput calldata input,
        bytes calldata signature
    ) external returns (uint256 newGrantVersion);
}
