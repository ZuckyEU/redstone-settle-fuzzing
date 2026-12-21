// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20Like {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

interface ISnapLike {
    function owner() external view returns (address);
    function assets(address rwa) external view returns (
        address priceFeed,
        uint16 discountBps,
        uint32 maxAge,
        uint256 maxExposure,
        uint256 exposure,
        uint256 maxPrice
    );
    function stable() external view returns (address);
    function stablePriceInRange() external view returns (bool);
    function maxAmountIn(address rwa) external view returns (uint256);
    function accounted(address rwa) external view returns (uint256);
    function paused() external view returns (bool);
    function depegCheckDisabled() external view returns (bool);
    function quote(address rwa, uint256 amountIn) external view returns (uint256);
    function sell(address rwa, uint256 amountIn, uint256 minOut) external returns (uint256);
    function pause() external;
    function unpause() external;
}

interface VmHandler {
    function prank(address sender) external;
}

contract SettleHandler {
    struct Snapshot {
        bool accountingOk;
        uint256 accounted;
        uint256 exposure;
        bool balanceOk;
        uint256 balance;
    }

    address internal constant VM = address(uint160(uint256(keccak256("hevm cheat code"))));
    address public immutable midas;
    address public immutable openEden;
    address public immutable actor;

    address public lastMidasRwa;
    address public lastOpenEdenRwa;
    bool public saleSucceeded;
    bool public saleWithoutFunds;
    bool public overpaid;
    bool public approvalTheft;
    bool public controlCallSucceeded;
    bool public midasSellAccountingBroken;
    bool public openEdenSellAccountingBroken;

    constructor(address midas_, address openEden_, address actor_) {
        midas = midas_;
        openEden = openEden_;
        actor = actor_;
    }

    function probeSale(address rwa, uint256 rawAmount, uint256 rawMinOut) external {
        uint256 amountIn = (rawAmount % 1e18) + 1;
        uint256 minOut = rawMinOut % 1e18;
        _probeSale(midas, rwa, amountIn, minOut, true);
        _probeSale(openEden, rwa, amountIn, minOut, false);
    }

    function sellMidas(address rwa, uint256 rawAmount, uint256 rawMinOut) external {
        uint256 amountIn = _boundedAmount(midas, rwa, rawAmount);
        uint256 minOut = _boundedMinOut(midas, rwa, amountIn, rawMinOut);
        _probeSale(midas, rwa, amountIn, minOut, true);
    }

    function sellOpenEden(address rwa, uint256 rawAmount, uint256 rawMinOut) external {
        uint256 amountIn = _boundedAmount(openEden, rwa, rawAmount);
        uint256 minOut = _boundedMinOut(openEden, rwa, amountIn, rawMinOut);
        _probeSale(openEden, rwa, amountIn, minOut, false);
    }

    function probeControls(uint8 which) external {
        address target = (which & 1) == 0 ? midas : openEden;
        bytes memory callData;
        if (which % 6 == 0) callData = abi.encodeWithSelector(ISnapLike.pause.selector);
        if (which % 6 == 1) callData = abi.encodeWithSelector(ISnapLike.unpause.selector);
        if (which % 6 == 2) callData = abi.encodeWithSignature("upgradeTo(address)", address(0));
        if (which % 6 == 3) callData = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(0), bytes(""));
        if (which % 6 == 4) callData = abi.encodeWithSignature("setPauser(address)", actor);
        if (which % 6 == 5) callData = abi.encodeWithSignature("setFiller(address,bool)", actor, true);
        VmHandler(VM).prank(actor);
        (bool ok,) = target.call(callData);
        if (ok) controlCallSucceeded = true;
    }

    function _probeSale(address target, address rwa, uint256 amountIn, uint256 minOut, bool isMidas) internal {
        try ISnapLike(target).assets(rwa) returns (
            address priceFeed,
            uint16 _discountBps,
            uint32 _maxAge,
            uint256 _maxExposure,
            uint256 _exposure,
            uint256 _maxPrice
        ) {
            if (priceFeed != address(0)) {
                if (isMidas) lastMidasRwa = rwa;
                else lastOpenEdenRwa = rwa;
            }
        } catch {}

        Snapshot memory beforeSell = _snapshot(target, rwa);
        uint256 actorBalanceBefore = _readUint(
            rwa, abi.encodeWithSelector(IERC20Like.balanceOf.selector, actor)
        );
        uint256 allowanceBefore = _readUint(
            rwa, abi.encodeWithSelector(IERC20Like.allowance.selector, actor, target)
        );
        (bool ok, bytes memory data) = _callAsActor(
            target, abi.encodeWithSelector(ISnapLike.sell.selector, rwa, amountIn, minOut)
        );
        _checkSellAccounting(target, rwa, isMidas, beforeSell, ok);
        if (!ok) {
            return;
        }
        saleSucceeded = true;
        if (actorBalanceBefore < amountIn) saleWithoutFunds = true;
        if (allowanceBefore < amountIn) approvalTheft = true;
        if (data.length < 32) {
            overpaid = true;
            return;
        }
        uint256 amountOut = abi.decode(data, (uint256));
        try ISnapLike(target).quote(rwa, amountIn) returns (uint256 quoted) {
            if (amountOut > quoted) overpaid = true;
        } catch {
            overpaid = true;
        }
    }

    function _callAsActor(address target, bytes memory data) internal returns (bool, bytes memory) {
        VmHandler(VM).prank(actor);
        return target.call(data);
    }

    function _boundedAmount(address target, address rwa, uint256 rawAmount) internal view returns (uint256 amountIn) {
        amountIn = (rawAmount % 1e18) + 1;
        try ISnapLike(target).maxAmountIn(rwa) returns (uint256 maxIn) {
            if (maxIn != 0 && amountIn > maxIn) amountIn = maxIn;
        } catch {}
    }

    function _boundedMinOut(address target, address rwa, uint256 amountIn, uint256 rawMinOut)
        internal
        view
        returns (uint256 minOut)
    {
        try ISnapLike(target).quote(rwa, amountIn) returns (uint256 quoted) {
            if (quoted == type(uint256).max) return rawMinOut;
            return rawMinOut % (quoted + 1);
        } catch {
            return rawMinOut % 1e18;
        }
    }

    function _readAccounting(address target, address rwa)
        internal
        view
        returns (bool ok, uint256 accountedValue, uint256 exposureValue)
    {
        try ISnapLike(target).accounted(rwa) returns (uint256 currentAccounted) {
            try ISnapLike(target).assets(rwa) returns (
                address,
                uint16,
                uint32,
                uint256,
                uint256 currentExposure,
                uint256
            ) {
                return (true, currentAccounted, currentExposure);
            } catch {}
        } catch {}
    }

    function _snapshot(address target, address rwa) internal view returns (Snapshot memory result) {
        (result.accountingOk, result.accounted, result.exposure) = _readAccounting(target, rwa);
        (result.balanceOk, result.balance) = _readUintChecked(
            rwa, abi.encodeWithSelector(IERC20Like.balanceOf.selector, target)
        );
    }

    function _checkSellAccounting(address target, address rwa, bool isMidas, Snapshot memory beforeSell, bool succeeded)
        internal
    {
        Snapshot memory afterSell = _snapshot(target, rwa);
        if (!beforeSell.accountingOk || !afterSell.accountingOk) {
            _markAccountingBroken(isMidas);
            return;
        }
        if (!succeeded) {
            if (
                beforeSell.accounted != afterSell.accounted || beforeSell.exposure != afterSell.exposure
            ) _markAccountingBroken(isMidas);
            return;
        }
        if (!beforeSell.balanceOk || !afterSell.balanceOk || afterSell.balance < beforeSell.balance) {
            _markAccountingBroken(isMidas);
            return;
        }
        uint256 received = afterSell.balance - beforeSell.balance;
        if (
            afterSell.accounted < beforeSell.accounted || afterSell.exposure < beforeSell.exposure
                || afterSell.accounted - beforeSell.accounted != received
                || afterSell.exposure - beforeSell.exposure != received
        ) _markAccountingBroken(isMidas);
    }

    function _markAccountingBroken(bool isMidas) internal {
        if (isMidas) midasSellAccountingBroken = true;
        else openEdenSellAccountingBroken = true;
    }

    function _readUintChecked(address target, bytes memory data) internal view returns (bool ok, uint256 value) {
        (bool success, bytes memory result) = target.staticcall(data);
        if (!success || result.length < 32) return (false, 0);
        return (true, abi.decode(result, (uint256)));
    }

    function _readUint(address target, bytes memory data) internal view returns (uint256 value) {
        (bool ok, bytes memory result) = target.staticcall(data);
        if (ok && result.length >= 32) value = abi.decode(result, (uint256));
    }
}
