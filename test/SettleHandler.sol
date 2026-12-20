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

        uint256 balanceBefore = _readUint(rwa, abi.encodeWithSelector(IERC20Like.balanceOf.selector, actor));
        uint256 allowanceBefore = _readUint(
            rwa, abi.encodeWithSelector(IERC20Like.allowance.selector, actor, target)
        );
        (bool ok, bytes memory data) = _callAsActor(
            target, abi.encodeWithSelector(ISnapLike.sell.selector, rwa, amountIn, minOut)
        );
        if (!ok) return;
        saleSucceeded = true;
        if (balanceBefore < amountIn) saleWithoutFunds = true;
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

    function _readUint(address target, bytes memory data) internal view returns (uint256 value) {
        (bool ok, bytes memory result) = target.staticcall(data);
        if (ok && result.length >= 32) value = abi.decode(result, (uint256));
    }
}
