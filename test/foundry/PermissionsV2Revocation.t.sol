// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {DataPortabilityPermissionsV2Implementation} from "../../contracts/dataPortability/dataPortabilityPermissionsV2/DataPortabilityPermissionsV2Implementation.sol";
import {DataPortabilityPermissionsV2Proxy} from "../../contracts/dataPortability/dataPortabilityPermissionsV2/DataPortabilityPermissionsV2Proxy.sol";
import {IDataPortabilityPermissionsV2} from "../../contracts/dataPortability/dataPortabilityPermissionsV2/interfaces/IDataPortabilityPermissionsV2.sol";
import {IDataPortabilityServersV2} from "../../contracts/dataPortability/dataPortabilityServersV2/interfaces/IDataPortabilityServersV2.sol";

/// @dev Minimal stand-in for DataPortabilityServersV2: only the two views
///      PermissionsV2 reads (`activeServerId`, `getServer`).
contract MockServersV2 {
    mapping(address => address) public ownerOf;

    function setOwner(address server, address owner) external {
        ownerOf[server] = owner;
    }

    function activeServerId(address server) external view returns (bytes32) {
        return ownerOf[server] == address(0) ? bytes32(0) : bytes32(uint256(uint160(server)));
    }

    function getServer(bytes32 id) external view returns (IDataPortabilityServersV2.ServerInfo memory info) {
        address server = address(uint160(uint256(id)));
        info.id = id;
        info.ownerAddress = ownerOf[server];
        info.serverAddress = server;
    }
}

/// @dev Signing helpers shared by the unit tests and the invariant handler.
abstract contract PermSigner is Test {
    bytes32 internal constant GRANT_REGISTRATION_TYPEHASH = keccak256(
        "GrantRegistration(address grantorAddress,bytes32 granteeId,string[] scopes,uint256 grantVersion,uint256 expiresAt)"
    );
    bytes32 internal constant GRANT_REVOCATION_TYPEHASH =
        keccak256("GrantRevocation(address grantorAddress,bytes32 grantId,uint256 grantVersion)");
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    function _domain(address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256("Vana Data Portability"),
                keccak256("1"),
                chainId,
                verifyingContract
            )
        );
    }

    function _hashScopes(string[] memory scopes) internal pure returns (bytes32) {
        bytes32[] memory h = new bytes32[](scopes.length);
        for (uint256 i; i < scopes.length; ++i) h[i] = keccak256(bytes(scopes[i]));
        return keccak256(abi.encodePacked(h));
    }

    function _signGrant(
        uint256 pk,
        bytes32 domain,
        IDataPortabilityPermissionsV2.AddPermissionInput memory input
    ) internal pure returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(
                GRANT_REGISTRATION_TYPEHASH,
                input.grantorAddress,
                input.granteeId,
                _hashScopes(input.scopes),
                input.grantVersion,
                input.expiresAt
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _signRevoke(
        uint256 pk,
        bytes32 domain,
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input
    ) internal pure returns (bytes memory) {
        bytes32 structHash =
            keccak256(abi.encode(GRANT_REVOCATION_TYPEHASH, input.grantorAddress, input.grantId, input.grantVersion));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _scopes1(string memory a) internal pure returns (string[] memory s) {
        s = new string[](1);
        s[0] = a;
    }

    function _deploy(address admin, address servers) internal returns (DataPortabilityPermissionsV2Implementation p) {
        DataPortabilityPermissionsV2Implementation impl = new DataPortabilityPermissionsV2Implementation();
        p = DataPortabilityPermissionsV2Implementation(
            address(
                new DataPortabilityPermissionsV2Proxy(
                    address(impl),
                    abi.encodeCall(DataPortabilityPermissionsV2Implementation.initialize, (admin))
                )
            )
        );
        vm.prank(admin);
        p.setDataPortabilityServers(servers);
    }
}

contract PermissionsV2RevocationTest is PermSigner {
    DataPortabilityPermissionsV2Implementation internal perms;
    MockServersV2 internal servers;

    address internal admin = makeAddr("admin");
    address internal relayer = makeAddr("relayer");
    uint256 internal grantorPk = 0xA11CE;
    uint256 internal serverPk = 0x5E12;
    uint256 internal attackerPk = 0xBAD;
    address internal grantor;
    address internal server;
    bytes32 internal constant GRANTEE = bytes32(uint256(0xB1D));
    bytes32 internal id;
    bytes32 internal domain;
    uint256 internal STEP;

    event PermissionSet(
        bytes32 indexed id,
        address indexed grantorAddress,
        bytes32 indexed granteeId,
        string[] scopes,
        uint256 grantVersion,
        uint256 expiresAt
    );
    event PermissionRevoked(
        bytes32 indexed id, address indexed grantorAddress, bytes32 indexed granteeId, uint256 grantVersion
    );
    event PermissionSignedByDelegate(bytes32 indexed id, address indexed grantorAddress, address indexed delegate);

    function setUp() public {
        vm.warp(1_800_000_000);
        grantor = vm.addr(grantorPk);
        server = vm.addr(serverPk);
        servers = new MockServersV2();
        servers.setOwner(server, grantor);
        perms = _deploy(admin, address(servers));
        domain = perms.domainSeparator();
        id = perms.grantId(grantor, GRANTEE);
        STEP = perms.MAX_GRANT_VERSION_STEP();
        assertEq(domain, _domain(address(perms), block.chainid), "domain matches the gateway's EIP-712 domain");
    }

    // ---------- helpers ----------

    function _grantInput(uint256 version, uint256 expiresAt, string memory scope)
        internal
        view
        returns (IDataPortabilityPermissionsV2.AddPermissionInput memory)
    {
        return IDataPortabilityPermissionsV2.AddPermissionInput({
            grantorAddress: grantor,
            granteeId: GRANTEE,
            scopes: _scopes1(scope),
            grantVersion: version,
            expiresAt: expiresAt
        });
    }

    function _grantBy(uint256 pk, uint256 version, uint256 expiresAt) internal {
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(version, expiresAt, "a.read");
        vm.prank(relayer);
        perms.addPermissionWithSignature(input, _signGrant(pk, domain, input));
    }

    function _revokeInput(uint256 version) internal view returns (IDataPortabilityPermissionsV2.RevokePermissionInput memory) {
        return IDataPortabilityPermissionsV2.RevokePermissionInput({grantorAddress: grantor, grantId: id, grantVersion: version});
    }

    function _stored() internal view returns (uint256) {
        return perms.permissions(id).grantVersion;
    }

    /// @dev The revoke jump is STEP plus an unpredictable offset below 2^128.
    function _assertJump(uint256 newVersion, uint256 base) internal pure {
        assertGe(newVersion, base + STEP_C, "jump at least STEP");
        assertLt(newVersion, base + STEP_C + (uint256(1) << 128), "offset below 2^128");
    }

    uint256 internal constant STEP_C = uint256(1) << 64;

    function _revokeBy(uint256 pk, uint256 version) internal returns (uint256) {
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(version);
        bytes memory sig = _signRevoke(pk, domain, input);
        vm.prank(relayer);
        return perms.revokePermissionWithSignature(input, sig);
    }

    // ---------- signed revoke: the gateway's GrantRevocation lands on chain ----------

    function test_grantorSignedRevoke_relayedByAnyone() public {
        _grantBy(serverPk, 1, 0); // perpetual grant written by the user's server
        assertTrue(perms.isActive(id));

        uint256 newVersion = _revokeBy(grantorPk, 2);

        _assertJump(newVersion, 2);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
        assertEq(perms.grantorVersion(id), newVersion);
        IDataPortabilityPermissionsV2.Permission memory p = perms.permissions(id);
        assertEq(p.grantVersion, newVersion);
        assertEq(p.expiresAt, block.timestamp - 1);
        assertEq(p.scopes.length, 1, "scopes kept: the record says what was revoked");
    }

    function test_signedRevoke_emitsIndexerEvents() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(5);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        vm.recordLogs();
        uint256 newVersion = perms.revokePermissionWithSignature(input, sig);
        _assertJump(newVersion, 5);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2, "grantor revoke emits no delegate event");
        assertEq(logs[0].topics[0], PermissionSet.selector);
        assertEq(logs[0].topics[1], id);
        (, uint256 setVersion, uint256 setExpiry) = abi.decode(logs[0].data, (string[], uint256, uint256));
        assertEq(setVersion, newVersion);
        assertEq(setExpiry, block.timestamp - 1);
        assertEq(logs[1].topics[0], PermissionRevoked.selector);
        assertEq(logs[1].topics[1], id);
        assertEq(abi.decode(logs[1].data, (uint256)), newVersion, "indexer reads the new version here");
    }

    function test_signedRevoke_replayRejected() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);
        uint256 newVersion = perms.revokePermissionWithSignature(input, sig);

        vm.expectRevert(
            abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, newVersion, 2)
        );
        perms.revokePermissionWithSignature(input, sig);
    }

    function test_oldRevokeCannotKillALaterRegrant() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory oldRevoke = _signRevoke(grantorPk, domain, input);
        perms.revokePermissionWithSignature(input, oldRevoke);

        _grantBy(grantorPk, _stored() + 1, 0); // user re-grants
        assertTrue(perms.isActive(id));

        vm.expectRevert(); // InvalidGrantVersion: the old nonce is below the stored version
        perms.revokePermissionWithSignature(input, oldRevoke);
        assertTrue(perms.isActive(id));
    }

    function test_signedRevoke_kills_queuedGrantorSignatures() public {
        _grantBy(grantorPk, 1, 0);
        // The user signed an update at v=3 earlier and it never got relayed.
        IDataPortabilityPermissionsV2.AddPermissionInput memory queued = _grantInput(3, 0, "a.read");
        bytes memory queuedSig = _signGrant(grantorPk, domain, queued);

        _revokeBy(grantorPk, 2);

        vm.expectRevert();
        perms.addPermissionWithSignature(queued, queuedSig);
        assertFalse(perms.isActive(id));
    }

    // ---------- part 3: a still-registered server cannot overwrite the revocation ----------

    function test_registeredServerCannotRegrantAfterGrantorRevoke() public {
        _grantBy(serverPk, 1, 0);
        _revokeBy(grantorPk, 2);
        assertEq(servers.ownerOf(server), grantor, "server is still registered");

        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(_stored() + 1, 0, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
        assertFalse(perms.isActive(id));
    }

    function test_registeredServerCannotRegrantAfterDirectRevoke() public {
        _grantBy(serverPk, 1, 0);
        vm.prank(grantor);
        perms.revokePermission(id);
        assertTrue(perms.revokedByGrantor(id));

        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(_stored() + 1, 0, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
    }

    function test_serverNarrowingWriteAlsoBlocked() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        // Even a write with a past expiry is refused: the slot stays as the grantor left it.
        IDataPortabilityPermissionsV2.AddPermissionInput memory input =
            _grantInput(_stored() + 1, block.timestamp - 10, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
    }

    function test_grantorSignedRegrant_liftsLock_thenServerWorksAgain() public {
        _grantBy(serverPk, 1, 0);
        _revokeBy(grantorPk, 2);
        _grantBy(grantorPk, _stored() + 1, 0);
        assertFalse(perms.revokedByGrantor(id));
        assertTrue(perms.isActive(id));
        _grantBy(serverPk, _stored() + 1, 0);
        assertTrue(perms.isActive(id));
    }

    function test_grantorDirectRegrant_liftsLock() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        IDataPortabilityPermissionsV2.AddPermissionInput memory reGrant = _grantInput(_stored() + 1, 0, "a.read");
        vm.prank(grantor);
        perms.addPermission(reGrant);
        assertFalse(perms.revokedByGrantor(id));
        assertTrue(perms.isActive(id));
    }

    // ---------- delegate-signed revoke ----------

    function test_delegateSignedRevoke_revokesWithoutLock() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(serverPk, domain, input);
        vm.expectEmit(true, true, true, true, address(perms));
        emit PermissionSignedByDelegate(id, grantor, server);
        perms.revokePermissionWithSignature(input, sig);
        assertFalse(perms.isActive(id));
        assertFalse(perms.revokedByGrantor(id), "a server revoke is not the owner's decision");
        _grantBy(serverPk, _stored() + 1, 0); // the server may re-grant its own revoke
        assertTrue(perms.isActive(id));
    }

    /// @dev A server revoke on a locked slot would only move the version and
    ///      kill the grantor's pending re-grant signature.
    function test_delegateRevoke_refusedOnLockedSlot_regrantSurvives() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        uint256 locked = _stored();
        IDataPortabilityPermissionsV2.AddPermissionInput memory reGrant = _grantInput(locked + 1, 0, "a.read");
        bytes memory reGrantSig = _signGrant(grantorPk, domain, reGrant);

        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(locked + 1);
        bytes memory sig = _signRevoke(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.revokePermissionWithSignature(input, sig);
        assertTrue(perms.revokedByGrantor(id));
        assertEq(_stored(), locked);

        perms.addPermissionWithSignature(reGrant, reGrantSig);
        assertTrue(perms.isActive(id));
    }

    /// @dev Spec review P1-1: a registration the grantor signed in advance at
    ///      a far version (not landable yet) must not become landable after a
    ///      revoke and undo it.
    function test_farFuturePresignedGrant_cannotUndoRevoke() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.AddPermissionInput[] memory far =
            new IDataPortabilityPermissionsV2.AddPermissionInput[](4);
        far[0] = _grantInput(1 + 2 * STEP, 0, "a.read");
        far[1] = _grantInput(2 + 2 * STEP, 0, "a.read");
        far[2] = _grantInput(1 + STEP + 1, 0, "a.read");
        far[3] = _grantInput(3 * STEP, 0, "a.read");
        bytes[] memory sigs = new bytes[](4);
        for (uint256 i; i < 4; ++i) sigs[i] = _signGrant(grantorPk, domain, far[i]);

        _revokeBy(grantorPk, 2);
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert();
            perms.addPermissionWithSignature(far[i], sigs[i]);
        }
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    function test_deregisteredServerCannotRevoke() public {
        _grantBy(grantorPk, 1, 0);
        servers.setOwner(server, address(0));
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.GrantorMismatch.selector, grantor, server));
        perms.revokePermissionWithSignature(input, sig);
    }

    // ---------- negative signature cases ----------

    function test_strangerSignatureRejected() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(attackerPk, domain, input);
        vm.expectRevert(
            abi.encodeWithSelector(IDataPortabilityPermissionsV2.GrantorMismatch.selector, grantor, vm.addr(attackerPk))
        );
        perms.revokePermissionWithSignature(input, sig);
    }

    function test_wrongChainOrContractOrTypeRejected() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes[] memory bad = new bytes[](3);
        bad[0] = _signRevoke(grantorPk, _domain(address(perms), block.chainid + 1), input);
        bad[1] = _signRevoke(grantorPk, _domain(address(0xC0FFEE), block.chainid), input);
        // A GrantRegistration signature with the same leading fields is not a GrantRevocation.
        bad[2] = _signGrant(grantorPk, domain, _grantInput(2, 0, "a.read"));
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(); // recovers some other address -> GrantorMismatch
            perms.revokePermissionWithSignature(input, bad[i]);
        }
        assertTrue(perms.isActive(id));
    }

    function test_signatureForAnotherGrantorRejected() public {
        _grantBy(grantorPk, 1, 0);
        // The attacker signs a revocation naming themselves as grantor for this slot id.
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = IDataPortabilityPermissionsV2
            .RevokePermissionInput({grantorAddress: vm.addr(attackerPk), grantId: id, grantVersion: 2});
        bytes memory sig = _signRevoke(attackerPk, domain, input);
        vm.expectRevert(
            abi.encodeWithSelector(IDataPortabilityPermissionsV2.GrantorMismatch.selector, grantor, vm.addr(attackerPk))
        );
        perms.revokePermissionWithSignature(input, sig);
    }

    function test_highSMalleableSignatureRejected() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes32 structHash =
            keccak256(abi.encode(GRANT_REVOCATION_TYPEHASH, input.grantorAddress, input.grantId, input.grantVersion));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(grantorPk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory flipped = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(); // OZ ECDSA rejects high-s
        perms.revokePermissionWithSignature(input, flipped);
    }

    function test_notFound() public {
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(1);
        bytes memory sig = _signRevoke(grantorPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.PermissionNotFound.selector, id));
        perms.revokePermissionWithSignature(input, sig);
    }

    function testFuzz_versionWindow(uint256 stored, uint256 signed) public {
        stored = bound(stored, 1, STEP);
        _grantBy(grantorPk, stored, 0); // grantor write: grantorVersion == stored
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(signed);
        bytes memory sig = _signRevoke(grantorPk, domain, input);
        bool inWindow = signed > stored && signed - stored <= STEP;
        if (!inWindow) {
            vm.expectRevert(
                abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, stored, signed)
            );
        }
        perms.revokePermissionWithSignature(input, sig);
        assertEq(perms.isActive(id), !inWindow);
        if (inWindow) _assertJump(_stored(), signed);
    }

    /// @dev Server-written versions do not move the grantor's window.
    function testFuzz_grantorRevokeIgnoresServerVersions(uint256 serverJump, uint256 signed) public {
        _grantBy(grantorPk, 1, 0);
        serverJump = bound(serverJump, 1, STEP);
        _grantBy(serverPk, 1 + serverJump, 0); // pre-emptive server write
        uint256 stored = 1 + serverJump;
        signed = bound(signed, 2, stored + STEP);
        uint256 newVersion = _revokeBy(grantorPk, signed);
        _assertJump(newVersion, signed > stored ? signed : stored);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    // ---------- paused ----------

    function test_pausedContract_stillRevokes() public {
        _grantBy(serverPk, 1, 0);
        vm.prank(admin);
        perms.pause();
        _revokeBy(grantorPk, 2);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));

        // Writes stay blocked while paused.
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(_stored() + 1, 0, "a.read");
        bytes memory sig = _signGrant(grantorPk, domain, input);
        vm.expectRevert();
        perms.addPermissionWithSignature(input, sig);
    }

    // ---------- saturation ----------

    /// @dev `_permissions` is the first declared state variable (slot 0) of
    ///      the non-ERC-7201 storage; Permission.grantVersion is field 3.
    function _setStoredVersion(uint256 v) internal {
        bytes32 base = keccak256(abi.encode(id, uint256(0)));
        vm.store(address(perms), bytes32(uint256(base) + 3), bytes32(v));
        assertEq(perms.permissions(id).grantVersion, v, "storage slot assumption");
    }

    function test_saturation_signedRevokeStillWorks_slotFrozen() public {
        _grantBy(grantorPk, 1, 0);
        _setStoredVersion(type(uint256).max - 5);

        uint256 newVersion = _revokeBy(grantorPk, type(uint256).max - 1);
        assertEq(newVersion, type(uint256).max);
        assertFalse(perms.isActive(id));

        vm.prank(grantor);
        vm.expectRevert(); // nothing is above type(uint256).max: the slot stays revoked
        perms.addPermission(_grantInput(type(uint256).max, 0, "a.read"));
    }

    function test_saturation_directRevoke() public {
        _grantBy(grantorPk, 1, 0);
        _setStoredVersion(type(uint256).max);
        vm.prank(grantor);
        assertEq(perms.revokePermission(id), type(uint256).max);
        assertFalse(perms.isActive(id));
    }

    // ---------- liveness: a server cannot make the grantor's revoke stale ----------

    /// @dev Attacker review P1-1: a registered server front-runs (or writes
    ///      ahead pre-emptively) at a higher version. The grantor's signed
    ///      revoke still lands and locks the server out.
    function test_serverFrontRun_doesNotStopGrantorRevoke() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        _grantBy(serverPk, 1 + STEP, 0); // far ahead, perpetual
        uint256 serverVersion = _stored();

        uint256 newVersion = perms.revokePermissionWithSignature(input, sig);
        _assertJump(newVersion, serverVersion);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
        vm.expectRevert(); // spent
        perms.revokePermissionWithSignature(input, sig);
    }

    /// @dev Same, when the server front-runs with its own revoke + re-grant.
    function test_serverRevokeThenRegrant_doesNotStopGrantorRevoke() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        _revokeBy(serverPk, 2);
        _grantBy(serverPk, _stored() + 1, 0);
        assertTrue(perms.isActive(id));

        perms.revokePermissionWithSignature(input, sig);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    /// @dev Spec review P2-2: slots revoked before the upgrade have no lock.
    ///      Pinned: a delegate can still write them until the grantor revokes
    ///      again (the gateway backfill is what closes this).
    function test_limit_preUpgradeRevokedSlotHasNoLock() public {
        _grantBy(serverPk, 1, 0);
        // v1-era revoke: a grantor upsert with a past expiry, made BEFORE the
        // upgrade, so no v3 state was written for it.
        vm.prank(grantor);
        perms.addPermission(_grantInput(2, block.timestamp - 1, "a.read"));
        _forgetV3State();
        assertFalse(perms.revokedByGrantor(id));
        _grantBy(serverPk, 3, 0);
        assertTrue(perms.isActive(id), "known limit until the backfill revokes it again");
    }

    /// @dev StorageV2 mappings: _revokedByGrantor slot 2, _grantorVersion
    ///      slot 3, _grantorFloorSet slot 4. Zeroing them makes the slot look
    ///      as it does right after the v3 upgrade.
    function _forgetV3State() internal {
        vm.store(address(perms), keccak256(abi.encode(id, uint256(2))), bytes32(0));
        vm.store(address(perms), keccak256(abi.encode(id, uint256(3))), bytes32(0));
        vm.store(address(perms), keccak256(abi.encode(id, uint256(4))), bytes32(0));
    }

    /// @dev Re-review P1-B: a revocation the gateway stored but never sent
    ///      (flag off) must not land on a slot the user re-granted later.
    function test_preUpgradeSlot_staleRevocationCannotKillLaterRegrant() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory stale = _revokeInput(2);
        bytes memory staleSig = _signRevoke(grantorPk, domain, stale); // stored at the gateway, never sent
        _grantBy(serverPk, 3, 0); // the pair was re-granted on chain
        _forgetV3State(); // all of this happened before the upgrade
        assertEq(perms.grantorVersion(id), 3, "untouched slot: floor is the stored version");

        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 3, 2));
        perms.revokePermissionWithSignature(stale, staleSig);
        assertTrue(perms.isActive(id));

        _revokeBy(grantorPk, 4); // a fresh revocation lands
        assertFalse(perms.isActive(id));
    }

    /// @dev Same slot, but a server writes first after the upgrade (far
    ///      ahead): the floor freezes at the pre-upgrade version, so the stale
    ///      signature still fails and a fresh grantor revoke still lands.
    function test_preUpgradeSlot_firstServerWriteSeedsFloor() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory stale = _revokeInput(2);
        bytes memory staleSig = _signRevoke(grantorPk, domain, stale);
        _grantBy(serverPk, 3, 0);
        _forgetV3State();

        _grantBy(serverPk, 3 + STEP, 0); // first post-upgrade write
        assertEq(perms.grantorVersion(id), 3);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 3, 2));
        perms.revokePermissionWithSignature(stale, staleSig);

        _revokeBy(grantorPk, 4); // liveness: below the server's version, above the floor
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    /// @dev Re-review P2-C: a grantor upsert with a past expiry is a revoke
    ///      in the legacy form; it must set the lock, not clear it.
    function test_expiredGrantorUpsert_setsLock() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        uint256 v = _stored() + 1;
        vm.prank(grantor);
        perms.addPermission(_grantInput(v, block.timestamp - 1, "a.read"));
        assertTrue(perms.revokedByGrantor(id), "expired grantor write keeps the lock");

        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(v + 1, 0, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
        assertFalse(perms.isActive(id));

        // on an unlocked slot too: the expired grantor write locks it
        bytes32 otherGrantee = bytes32(uint256(0xC0DE));
        bytes32 otherId = perms.grantId(grantor, otherGrantee);
        IDataPortabilityPermissionsV2.AddPermissionInput memory first = _grantInput(1, 0, "a.read");
        first.granteeId = otherGrantee;
        perms.addPermissionWithSignature(first, _signGrant(serverPk, domain, first));
        first.grantVersion = 2;
        first.expiresAt = block.timestamp - 1;
        vm.prank(grantor);
        perms.addPermission(first);
        assertTrue(perms.revokedByGrantor(otherId));
    }

    /// @dev Known limit, pinned (round-3 P2-2; round-4 chose fail-closed):
    ///      a time-limited grantor grant relayed after its expiry locks the
    ///      slot. The server cannot re-grant; a new grantor signature can.
    function test_limit_lateRelayedExpiredGrantorGrant_locks() public {
        _grantBy(serverPk, 1, 0);
        IDataPortabilityPermissionsV2.AddPermissionInput memory timed =
            _grantInput(5, block.timestamp + 60, "a.read");
        bytes memory sig = _signGrant(grantorPk, domain, timed);
        vm.warp(block.timestamp + 61);
        perms.addPermissionWithSignature(timed, sig);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
        IDataPortabilityPermissionsV2.AddPermissionInput memory again = _grantInput(6, 0, "a.read");
        bytes memory serverSig = _signGrant(serverPk, domain, again);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(again, serverSig);
        _grantBy(grantorPk, 6, 0);
        assertTrue(perms.isActive(id));
        assertFalse(perms.revokedByGrantor(id));
    }

    /// @dev Round-4 P2-A, pinned: an expired grantor signature relayed late
    ///      makes a pending signed revoke stale (held-signature class, see
    ///      test_limit_heldGrantorGrant_frontRunsSignedRevoke), but the slot
    ///      ends inactive AND locked: the server cannot re-open it.
    function test_limit_expiredGrantorSignature_cancelsRevokeButLocks() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.AddPermissionInput memory timed =
            _grantInput(5, block.timestamp + 60, "a.read");
        bytes memory sig = _signGrant(grantorPk, domain, timed);
        vm.warp(block.timestamp + 61);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory rIn = _revokeInput(2);
        bytes memory revokeSig = _signRevoke(grantorPk, domain, rIn); // the user's revoke, unsent
        perms.addPermissionWithSignature(timed, sig); // relayed by anyone first
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 5, 2));
        perms.revokePermissionWithSignature(rIn, revokeSig);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id), "slot stays closed to the server");
        IDataPortabilityPermissionsV2.AddPermissionInput memory again = _grantInput(6, 0, "a.read");
        bytes memory serverSig = _signGrant(serverPk, domain, again);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(again, serverSig);
    }

    /// @dev Round-3 P3-1: a direct legacy revoke that expires this second locks.
    function test_directLegacyRevoke_expiringNow_locks() public {
        _grantBy(serverPk, 1, 0);
        vm.prank(grantor);
        perms.addPermission(_grantInput(2, block.timestamp, "a.read"));
        assertTrue(perms.revokedByGrantor(id));
    }

    /// @dev Round-3 P3-3: on a slot untouched since the upgrade, a server
    ///      revoke first must not move the grantor's floor to its jumped
    ///      version (the floor is seeded BEFORE the write).
    function test_preUpgradeSlot_serverRevokeFirst_grantorRevokeStillLands() public {
        _grantBy(serverPk, 1, 0);
        _forgetV3State();
        _revokeBy(serverPk, 2);
        assertEq(perms.grantorVersion(id), 1);
        _grantBy(serverPk, _stored() + 1, 0);
        _revokeBy(grantorPk, 2); // above the pre-upgrade floor
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    /// @dev Known limit, pinned (re-review P1-A): an app holding EXTRA
    ///      grantor-signed registrations above the revoke's version can land
    ///      one first and make that signed revoke stale. Each held signature
    ///      buys one such race; the grantor's direct revokePermission always
    ///      works, and the gateway asks for a new signature above the chain.
    function test_limit_heldGrantorGrant_frontRunsSignedRevoke() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.AddPermissionInput memory held = _grantInput(1 + STEP, 0, "a.read");
        bytes memory heldSig = _signGrant(grantorPk, domain, held); // collected at onboarding
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        perms.addPermissionWithSignature(held, heldSig); // front-run
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 1 + STEP, 2));
        perms.revokePermissionWithSignature(input, sig);

        _revokeBy(grantorPk, 2 + STEP); // re-signed above the chain: lands
        assertFalse(perms.isActive(id));
        vm.prank(grantor);
        perms.revokePermission(id); // and the direct path always works
        assertTrue(perms.revokedByGrantor(id));
    }

    function test_version() public view {
        assertEq(perms.version(), 3);
        assertEq(perms.grantorVersion(bytes32(uint256(1))), 0);
        assertEq(perms.GRANT_REVOCATION_TYPEHASH(), GRANT_REVOCATION_TYPEHASH);
    }
}

// =====================================================================
// Stateful invariant test: random call sequences by grantor, a registered
// server, a deregistered server and a stranger, with every signature ever
// produced kept in a pool and replayed at random.
// =====================================================================

contract RevocationHandler is PermSigner {
    DataPortabilityPermissionsV2Implementation public perms;
    MockServersV2 public servers;
    address public admin;
    bytes32 public id;
    bytes32 internal domain;
    uint256 internal step;

    uint256 internal constant GRANTOR_PK = 0xA11CE;
    uint256 internal constant SERVER_PK = 0x5E12;
    uint256 internal constant STRANGER_PK = 0xBAD;
    address public grantor;
    address public server;
    bytes32 internal constant GRANTEE = bytes32(uint256(0xB1D));

    // ---- ghost state ----
    /// @dev true from an owner revoke until the next owner-authorized grant.
    bool public ghostOwnerRevoked;
    /// @dev number of owner revokes / owner grants that landed so far.
    uint256 public ownerRevokeEpoch;
    uint256 public ownerGrantEpoch;
    /// @dev set if a grant signed by the owner BEFORE an owner revoke landed after it.
    bool public staleOwnerGrantLanded;
    /// @dev set if an owner revoke landed whose signed version is not above
    ///      an owner grant that already landed. Versions order a grantor's
    ///      own messages: a revoke the grantor signed at a HIGHER version
    ///      than a later re-grant legitimately wins (the gateway prevents
    ///      that order by requiring each new signature above the last one).
    bool public staleOwnerRevokeLanded;
    uint256 public maxOwnerGrantVersionLanded;
    /// @dev set if anyone but the grantor got a direct revoke through.
    bool public nonGrantorDirectRevoke;
    /// @dev set if a delegate-authored write (grant or revoke) landed while the owner lock was on.
    bool public delegateWroteWhileLocked;
    /// @dev the slot version after the owner's last landed write, as the
    ///      owner's own client would know it (from its tx results).
    uint256 public ownerKnownVersion;
    /// @dev set if a fresh owner revocation signed at ownerKnownVersion + 1
    ///      failed to land (liveness).
    bool public ownerRevokeBlocked;
    uint256 public liveRevokes;

    struct GrantSig {
        IDataPortabilityPermissionsV2.AddPermissionInput input;
        bytes sig;
        bool byOwner;
        uint256 revokeEpochAtSigning;
    }

    struct RevokeSig {
        IDataPortabilityPermissionsV2.RevokePermissionInput input;
        bytes sig;
        bool byOwner;
        uint256 grantEpochAtSigning;
    }

    GrantSig[] internal grantPool;
    RevokeSig[] internal revokePool;

    mapping(bytes4 => uint256) public calls;

    constructor() {
        vm.warp(1_800_000_000);
        admin = makeAddr("admin");
        grantor = vm.addr(GRANTOR_PK);
        server = vm.addr(SERVER_PK);
        servers = new MockServersV2();
        servers.setOwner(server, grantor);
        perms = _deploy(admin, address(servers));
        domain = perms.domainSeparator();
        id = perms.grantId(grantor, GRANTEE);
        step = perms.MAX_GRANT_VERSION_STEP();
        // first write by the owner so every action has a slot to act on
        _ownerGrant(1, 0);
    }

    function poolSizes() external view returns (uint256, uint256) {
        return (grantPool.length, revokePool.length);
    }

    function _pk(uint8 who) internal pure returns (uint256) {
        uint8 w = who % 3;
        return w == 0 ? GRANTOR_PK : (w == 1 ? SERVER_PK : STRANGER_PK);
    }

    function _stored() internal view returns (uint256) {
        return perms.permissions(id).grantVersion;
    }

    /// @dev Pick a version near the stored one, sometimes stale, sometimes in the window.
    function _pickVersion(uint256 seed) internal view returns (uint256) {
        uint256 s = _stored();
        uint256 mode = seed % 6;
        if (mode == 0) return s + 1;
        if (mode == 1) return s + 1 + (seed % 7);
        if (mode == 2) return s > 3 ? s - (seed % 3) : s; // stale
        if (mode == 3) return s + step; // edge of the window
        if (mode == 4) return s + step + 1 + (seed % 3); // just past the window
        return s + 2 * step + (seed % 3); // far: landable after a fixed +STEP jump
    }

    function _ownerGrant(uint256 version, uint256 expiresAt) internal {
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = IDataPortabilityPermissionsV2
            .AddPermissionInput(grantor, GRANTEE, _scopes1("a.read"), version, expiresAt);
        bytes memory sig = _signGrant(GRANTOR_PK, domain, input);
        perms.addPermissionWithSignature(input, sig);
        ownerGrantEpoch++;
        maxOwnerGrantVersionLanded = version;
        ownerKnownVersion = version;
        ghostOwnerRevoked = false;
    }

    /// Liveness: whatever servers and replays did before, a NEW owner
    /// revocation signed just above the owner's own last version lands.
    function ownerRevokeNow() external {
        calls[this.ownerRevokeNow.selector]++;
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input =
            IDataPortabilityPermissionsV2.RevokePermissionInput(grantor, id, ownerKnownVersion + 1);
        bytes memory sig = _signRevoke(GRANTOR_PK, domain, input);
        revokePool.push(RevokeSig(input, sig, true, ownerGrantEpoch));
        try perms.revokePermissionWithSignature(input, sig) returns (uint256 nv) {
            liveRevokes++;
            ownerRevokeEpoch++;
            ownerKnownVersion = nv;
            ghostOwnerRevoked = true;
        } catch {
            ownerRevokeBlocked = true;
        }
    }

    // ---------------- actions ----------------

    /// Sign a grant (owner, server or stranger) and submit it now or only keep it.
    function signGrant(uint8 who, uint256 seed, bool submitNow, bool expired) external {
        calls[this.signGrant.selector]++;
        uint256 pk = _pk(who);
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = IDataPortabilityPermissionsV2
            .AddPermissionInput(
                grantor, GRANTEE, _scopes1("a.read"), _pickVersion(seed), expired ? block.timestamp - 1 : 0
            );
        bytes memory sig = _signGrant(pk, domain, input);
        grantPool.push(GrantSig(input, sig, pk == GRANTOR_PK, ownerRevokeEpoch));
        if (submitNow) _submitGrant(grantPool.length - 1);
    }

    /// Sign a revocation and submit it now or only keep it.
    function signRevoke(uint8 who, uint256 seed, bool submitNow) external {
        calls[this.signRevoke.selector]++;
        uint256 pk = _pk(who);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input =
            IDataPortabilityPermissionsV2.RevokePermissionInput(grantor, id, _pickVersion(seed));
        bytes memory sig = _signRevoke(pk, domain, input);
        revokePool.push(RevokeSig(input, sig, pk == GRANTOR_PK, ownerGrantEpoch));
        if (submitNow) _submitRevoke(revokePool.length - 1);
    }

    /// Replay any grant signature ever produced.
    function replayGrant(uint256 i) external {
        if (grantPool.length == 0) return;
        calls[this.replayGrant.selector]++;
        _submitGrant(i % grantPool.length);
    }

    /// Replay any revocation signature ever produced.
    function replayRevoke(uint256 i) external {
        if (revokePool.length == 0) return;
        calls[this.replayRevoke.selector]++;
        _submitRevoke(i % revokePool.length);
    }

    function directRevoke(bool asGrantor) external {
        calls[this.directRevoke.selector]++;
        vm.prank(asGrantor ? grantor : server);
        try perms.revokePermission(id) returns (uint256 nv) {
            if (!asGrantor) nonGrantorDirectRevoke = true;
            ownerRevokeEpoch++;
            ownerKnownVersion = nv;
            ghostOwnerRevoked = true;
        } catch {}
    }

    function directGrant(uint256 seed) external {
        calls[this.directGrant.selector]++;
        vm.prank(grantor);
        uint256 v = _pickVersion(seed);
        try perms.addPermission(
            IDataPortabilityPermissionsV2.AddPermissionInput(grantor, GRANTEE, _scopes1("a.read"), v, 0)
        ) {
            ownerGrantEpoch++;
            if (v > maxOwnerGrantVersionLanded) maxOwnerGrantVersionLanded = v;
            ownerKnownVersion = v;
            ghostOwnerRevoked = false;
        } catch {}
    }

    function toggleServer(bool registered) external {
        calls[this.toggleServer.selector]++;
        servers.setOwner(server, registered ? grantor : address(0));
    }

    function togglePause(bool paused) external {
        calls[this.togglePause.selector]++;
        vm.startPrank(admin);
        if (paused && !perms.paused()) perms.pause();
        if (!paused && perms.paused()) perms.unpause();
        vm.stopPrank();
    }

    function warp(uint32 dt) external {
        calls[this.warp.selector]++;
        vm.warp(block.timestamp + (dt % 30 days));
    }

    // ---------------- submit + ghost bookkeeping ----------------

    function _submitGrant(uint256 i) internal {
        GrantSig storage g = grantPool[i];
        bool lockedBefore = perms.revokedByGrantor(id);
        try perms.addPermissionWithSignature(g.input, g.sig) {
            if (g.byOwner) {
                if (g.revokeEpochAtSigning < ownerRevokeEpoch) staleOwnerGrantLanded = true;
                ownerGrantEpoch++;
                if (g.input.grantVersion > maxOwnerGrantVersionLanded) {
                    maxOwnerGrantVersionLanded = g.input.grantVersion;
                }
                ownerKnownVersion = g.input.grantVersion;
                // an owner write that is already expired is a legacy-form
                // revoke: it sets the lock; an active one lifts it
                ghostOwnerRevoked = g.input.expiresAt != 0 && g.input.expiresAt <= block.timestamp;
            } else if (lockedBefore) {
                delegateWroteWhileLocked = true;
            }
        } catch {}
    }

    function _submitRevoke(uint256 i) internal {
        RevokeSig storage r = revokePool[i];
        bool lockedBefore = perms.revokedByGrantor(id);
        try perms.revokePermissionWithSignature(r.input, r.sig) returns (uint256 nv) {
            if (r.byOwner) {
                if (r.input.grantVersion <= maxOwnerGrantVersionLanded) staleOwnerRevokeLanded = true;
                ownerRevokeEpoch++;
                ownerKnownVersion = nv;
                ghostOwnerRevoked = true;
            } else if (lockedBefore) {
                delegateWroteWhileLocked = true;
            }
        } catch {}
    }
}

contract PermissionsV2RevocationInvariantTest is Test {
    RevocationHandler internal h;

    function setUp() public {
        h = new RevocationHandler();
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](11);
        sel[0] = RevocationHandler.signGrant.selector;
        sel[1] = RevocationHandler.signRevoke.selector;
        sel[2] = RevocationHandler.replayGrant.selector;
        sel[3] = RevocationHandler.replayRevoke.selector;
        sel[4] = RevocationHandler.directRevoke.selector;
        sel[5] = RevocationHandler.directGrant.selector;
        sel[6] = RevocationHandler.toggleServer.selector;
        sel[7] = RevocationHandler.togglePause.selector;
        sel[8] = RevocationHandler.warp.selector;
        sel[9] = RevocationHandler.signGrant.selector; // weight grants up
        sel[10] = RevocationHandler.ownerRevokeNow.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    /// I1: after the owner revokes, no sequence without a new owner
    ///     authorization makes the grant active again.
    function invariant_ownerRevokeIsFinalUntilOwnerRegrants() public view {
        if (h.ghostOwnerRevoked()) {
            assertFalse(h.perms().isActive(h.id()), "active after owner revoke without owner re-grant");
            assertTrue(h.perms().revokedByGrantor(h.id()), "lock lost without owner re-grant");
        }
    }

    /// I2: the on-chain lock matches the ghost model exactly.
    function invariant_lockMatchesModel() public view {
        assertEq(h.perms().revokedByGrantor(h.id()), h.ghostOwnerRevoked());
    }

    /// I3: a delegate never writes (grant or revoke) a grantor-locked slot.
    function invariant_noDelegateWriteWhileLocked() public view {
        assertFalse(h.delegateWroteWhileLocked());
    }

    /// I4: an owner grant signed before an owner revoke never lands after it.
    function invariant_noStaleOwnerGrant() public view {
        assertFalse(h.staleOwnerGrantLanded());
    }

    /// I5: an owner revoke never lands at or below the version of an owner
    ///     grant that already landed (a replayed old revoke cannot kill a re-grant).
    function invariant_noStaleOwnerRevoke() public view {
        assertFalse(h.staleOwnerRevokeLanded());
    }

    /// I6: only the stored grantor revokes directly.
    function invariant_onlyGrantorRevokesDirectly() public view {
        assertFalse(h.nonGrantorDirectRevoke());
    }

    /// L1 (liveness): a new owner revocation, signed just above the owner's
    ///     own last version, always lands, whatever servers wrote before.
    function invariant_ownerRevokeAlwaysLands() public view {
        assertFalse(h.ownerRevokeBlocked(), "owner revocation blocked");
    }

    function afterInvariant() external view {
        (uint256 g, uint256 r) = h.poolSizes();
        // the run must have exercised both pools, or it proved nothing
        assertGt(g + r, 0);
        assertGt(h.calls(RevocationHandler.signGrant.selector), 0, "no grants signed");
        assertGt(h.liveRevokes(), 0, "no owner revocation landed in this run");
    }
}
