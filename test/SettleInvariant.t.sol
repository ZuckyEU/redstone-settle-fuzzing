// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SettleHandler, ISnapLike} from "./SettleHandler.sol";

interface IERC20View {
    function decimals() external view returns (uint8);
}

interface IFeedView {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

contract SettleInvariant {
    address internal constant MIDAS = 0xdEEF55CD91aDb852fC6F7eb50a2411696Fd292Fe;
    address internal constant OPEN_EDEN = 0x4e8e43608e0a07BC8335f768a02571314F76a734;
    address internal constant ACTOR = 0xBEEF00000000000000000000000000000000f00D;

    SettleHandler internal handler;
    uint256 internal midasOwner;
    uint256 internal openEdenOwner;
    address internal midasPauser;
    address internal openEdenPauser;
    address[] internal invariantTargets;
    bool internal midasPaused;
    bool internal openEdenPaused;
    bool internal midasDepegDisabled;
    bool internal openEdenDepegDisabled;

    function setUp() public {
        handler = new SettleHandler(MIDAS, OPEN_EDEN, ACTOR);
        invariantTargets = new address[](1);
        invariantTargets[0] = address(handler);
        require(ISnapLike(MIDAS).owner() != ACTOR, "actor is owner");
        require(ISnapLike(OPEN_EDEN).owner() != ACTOR, "actor is owner");
        midasOwner = uint256(uint160(ISnapLike(MIDAS).owner()));
        openEdenOwner = uint256(uint160(ISnapLike(OPEN_EDEN).owner()));
        midasPauser = _readAddress(MIDAS, "pauser()");
        openEdenPauser = _readAddress(OPEN_EDEN, "pauser()");
        require(midasPauser != ACTOR && openEdenPauser != ACTOR, "actor is pauser");
        midasPaused = _readBool(MIDAS, "paused()");
        openEdenPaused = _readBool(OPEN_EDEN, "paused()");
        midasDepegDisabled = _readBool(MIDAS, "depegCheckDisabled()");
        openEdenDepegDisabled = _readBool(OPEN_EDEN, "depegCheckDisabled()");
    }

    function targetContracts() external view returns (address[] memory) {
        return invariantTargets;
    }

    function testCanary() public view {
        require(MIDAS.code.length > 0 && OPEN_EDEN.code.length > 0, "SNAP code missing");
        require(ISnapLike(MIDAS).owner() != address(0), "Midas owner missing");
        require(ISnapLike(OPEN_EDEN).owner() != address(0), "OpenEden owner missing");
    }

    function invariant_noOverpayment() public view {
        require(!handler.overpaid(), "sale paid above quote");
    }

    function invariant_noSaleWithoutReceivingTokens() public view {
        require(!handler.saleWithoutFunds(), "sale succeeded without received RWA");
    }

    function invariant_safeguardsHold() public view {
        _checkSafeguards(MIDAS, handler.lastMidasRwa());
        _checkSafeguards(OPEN_EDEN, handler.lastOpenEdenRwa());
    }

    function invariant_unprivilegedControlsStayFixed() public view {
        require(!handler.controlCallSucceeded(), "unprivileged control call succeeded");
        require(uint256(uint160(ISnapLike(MIDAS).owner())) == midasOwner, "Midas owner changed");
        require(uint256(uint160(ISnapLike(OPEN_EDEN).owner())) == openEdenOwner, "OpenEden owner changed");
        require(_readAddress(MIDAS, "pauser()") == midasPauser, "Midas pauser changed");
        require(_readAddress(OPEN_EDEN, "pauser()") == openEdenPauser, "OpenEden pauser changed");
        require(_readBool(MIDAS, "paused()") == midasPaused, "Midas pause changed");
        require(_readBool(OPEN_EDEN, "paused()") == openEdenPaused, "OpenEden pause changed");
        require(_readBool(MIDAS, "depegCheckDisabled()") == midasDepegDisabled, "Midas depeg changed");
        require(_readBool(OPEN_EDEN, "depegCheckDisabled()") == openEdenDepegDisabled, "OpenEden depeg changed");
    }

    function invariant_noApprovalTheft() public view {
        require(!handler.approvalTheft(), "sale spent an unavailable approval");
        require(!handler.saleSucceeded() || !handler.saleWithoutFunds(), "approval path moved funds without receipt");
    }

    function invariant_midasSellAccounting() public view {
        require(!handler.midasSellAccountingBroken(), "Midas sell accounting delta is incorrect");
    }

    function invariant_openEdenSellAccounting() public view {
        require(!handler.openEdenSellAccountingBroken(), "OpenEden sell accounting delta is incorrect");
    }

    function invariant_noUnprivilegedFreeze() public view {
        require(!handler.controlCallSucceeded(), "unprivileged caller gained freeze control");
        require(_readBool(MIDAS, "paused()") == midasPaused, "Midas was frozen by actor");
        require(_readBool(OPEN_EDEN, "paused()") == openEdenPaused, "OpenEden was frozen by actor");
    }

    function _checkSafeguards(address target, address rwa) internal view {
        if (rwa == address(0)) return;
        (address feed, , uint32 maxAge, uint256 maxExposure, uint256 exposure, uint256 maxPrice) = ISnapLike(target).assets(rwa);
        if (feed == address(0)) return;
        uint256 maxIn = ISnapLike(target).maxAmountIn(rwa);
        if (ISnapLike(target).paused() || !ISnapLike(target).stablePriceInRange()) {
            require(maxIn == 0, "gate did not close max input");
        }
        uint256 room = maxExposure > exposure ? maxExposure - exposure : 0;
        require(maxIn <= room, "max exposure bound exceeded");
        (bool usable, uint256 normalized) = _normalizedPrice(target, rwa, feed, maxAge);
        if (!usable || normalized > maxPrice) require(maxIn == 0, "price or age gate did not close");
    }

    function _normalizedPrice(address target, address rwa, address feed, uint32 maxAge)
        internal
        view
        returns (bool, uint256)
    {
        try IFeedView(feed).latestRoundData() returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
            if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) return (false, 0);
            uint8 feedDecimals = IFeedView(feed).decimals();
            uint8 stableDecimals = IERC20View(ISnapLike(target).stable()).decimals();
            uint8 rwaDecimals = IERC20View(rwa).decimals();
            if (feedDecimals > 18 || stableDecimals > 18 || rwaDecimals > 18) return (false, 0);
            uint256 units = (10 ** feedDecimals) * (10 ** rwaDecimals);
            uint256 value = uint256(answer) * (10 ** stableDecimals);
            return (true, (value * 1e18) / units);
        } catch {
            return (false, 0);
        }
    }

    function _readAddress(address target, string memory signature) internal view returns (address value) {
        (bool ok, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature));
        if (ok && data.length >= 32) value = abi.decode(data, (address));
    }

    function _readBool(address target, string memory signature) internal view returns (bool value) {
        (bool ok, bytes memory data) = target.staticcall(abi.encodeWithSignature(signature));
        if (ok && data.length >= 32) value = abi.decode(data, (bool));
    }
}
