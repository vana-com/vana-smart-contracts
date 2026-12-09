// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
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

        assertEq(newVersion, 2 + STEP);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
        IDataPortabilityPermissionsV2.Permission memory p = perms.permissions(id);
        assertEq(p.grantVersion, 2 + STEP);
        assertEq(p.expiresAt, block.timestamp - 1);
        assertEq(p.scopes.length, 1, "scopes kept: the record says what was revoked");
    }

    function test_signedRevoke_emitsIndexerEvents() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(5);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        vm.expectEmit(true, true, true, true, address(perms));
        emit PermissionSet(id, grantor, GRANTEE, _scopes1("a.read"), 5 + STEP, block.timestamp - 1);
        vm.expectEmit(true, true, true, true, address(perms));
        emit PermissionRevoked(id, grantor, GRANTEE, 5 + STEP);
        vm.recordLogs();
        perms.revokePermissionWithSignature(input, sig);
        assertEq(vm.getRecordedLogs().length, 2, "grantor revoke emits no delegate event");
    }

    function test_signedRevoke_replayRejected() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);
        perms.revokePermissionWithSignature(input, sig);

        vm.expectRevert(
            abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 2 + STEP, 2)
        );
        perms.revokePermissionWithSignature(input, sig);
    }

    function test_oldRevokeCannotKillALaterRegrant() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory oldRevoke = _signRevoke(grantorPk, domain, input);
        perms.revokePermissionWithSignature(input, oldRevoke);

        _grantBy(grantorPk, 2 + STEP + 1, 0); // user re-grants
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

        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(2 + STEP + 1, 0, "a.read");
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

        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(1 + STEP + 1, 0, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
    }

    function test_serverNarrowingWriteAlsoBlocked() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        // Even a write with a past expiry is refused: the slot stays as the grantor left it.
        IDataPortabilityPermissionsV2.AddPermissionInput memory input =
            _grantInput(2 + STEP + 1, block.timestamp - 10, "a.read");
        bytes memory sig = _signGrant(serverPk, domain, input);
        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.RevokedByGrantor.selector, id));
        perms.addPermissionWithSignature(input, sig);
    }

    function test_grantorSignedRegrant_liftsLock_thenServerWorksAgain() public {
        _grantBy(serverPk, 1, 0);
        _revokeBy(grantorPk, 2);
        _grantBy(grantorPk, 2 + STEP + 1, 0);
        assertFalse(perms.revokedByGrantor(id));
        assertTrue(perms.isActive(id));
        _grantBy(serverPk, 2 + STEP + 2, 0);
        assertTrue(perms.isActive(id));
    }

    function test_grantorDirectRegrant_liftsLock() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        vm.prank(grantor);
        perms.addPermission(_grantInput(2 + STEP + 1, 0, "a.read"));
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
        _grantBy(serverPk, 2 + STEP + 1, 0); // the server may re-grant its own revoke
        assertTrue(perms.isActive(id));
    }

    function test_delegateRevoke_doesNotLiftGrantorLock() public {
        _grantBy(grantorPk, 1, 0);
        _revokeBy(grantorPk, 2);
        _revokeBy(serverPk, 2 + STEP + 1);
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
        _grantBy(grantorPk, stored, 0);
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
        if (inWindow) assertEq(perms.permissions(id).grantVersion, signed + STEP);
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
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = _grantInput(2 + STEP + 1, 0, "a.read");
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

    // ---------- known limit, pinned so a change is noticed ----------

    /// @dev A registered server that front-runs the grantor's signed revoke
    ///      with a higher version makes that signature stale; the grantor's
    ///      direct `revokePermission` still works and then locks the server out.
    function test_limit_serverFrontRun_makesSignedRevokeStale_directRevokeStillWorks() public {
        _grantBy(grantorPk, 1, 0);
        IDataPortabilityPermissionsV2.RevokePermissionInput memory input = _revokeInput(2);
        bytes memory sig = _signRevoke(grantorPk, domain, input);

        _grantBy(serverPk, 5, 0); // front-run

        vm.expectRevert(abi.encodeWithSelector(IDataPortabilityPermissionsV2.InvalidGrantVersion.selector, 5, 2));
        perms.revokePermissionWithSignature(input, sig);

        vm.prank(grantor);
        perms.revokePermission(id);
        assertFalse(perms.isActive(id));
        assertTrue(perms.revokedByGrantor(id));
    }

    function test_version() public view {
        assertEq(perms.version(), 3);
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
    /// @dev set if a delegate-authored write landed while the owner lock was on.
    bool public delegateWroteWhileLocked;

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
        uint256 mode = seed % 4;
        if (mode == 0) return s + 1;
        if (mode == 1) return s + 1 + (seed % 7);
        if (mode == 2) return s > 3 ? s - (seed % 3) : s; // stale
        return s + step; // edge of the window
    }

    function _ownerGrant(uint256 version, uint256 expiresAt) internal {
        IDataPortabilityPermissionsV2.AddPermissionInput memory input = IDataPortabilityPermissionsV2
            .AddPermissionInput(grantor, GRANTEE, _scopes1("a.read"), version, expiresAt);
        bytes memory sig = _signGrant(GRANTOR_PK, domain, input);
        perms.addPermissionWithSignature(input, sig);
        ownerGrantEpoch++;
        maxOwnerGrantVersionLanded = version;
        ghostOwnerRevoked = false;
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
        try perms.revokePermission(id) {
            if (!asGrantor) nonGrantorDirectRevoke = true;
            ownerRevokeEpoch++;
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
                ghostOwnerRevoked = false;
            } else if (lockedBefore) {
                delegateWroteWhileLocked = true;
            }
        } catch {}
    }

    function _submitRevoke(uint256 i) internal {
        RevokeSig storage r = revokePool[i];
        try perms.revokePermissionWithSignature(r.input, r.sig) {
            if (r.byOwner) {
                if (r.input.grantVersion <= maxOwnerGrantVersionLanded) staleOwnerRevokeLanded = true;
                ownerRevokeEpoch++;
                ghostOwnerRevoked = true;
            }
        } catch {}
    }
}

contract PermissionsV2RevocationInvariantTest is Test {
    RevocationHandler internal h;

    function setUp() public {
        h = new RevocationHandler();
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](10);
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

    /// I3: a delegate never writes a grantor-locked slot.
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

    function afterInvariant() external view {
        (uint256 g, uint256 r) = h.poolSizes();
        // the run must have exercised both pools, or it proved nothing
        assertGt(g + r, 0);
    }
}
