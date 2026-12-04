pragma solidity 0.7.5;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @dev ERC20 that burns FEE_BPS of every transfer (mints are exact). Stands in for a fee-on-transfer native token.
 */
contract FeeOnTransferToken is ERC20 {
    uint256 public constant FEE_BPS = 100; // 1%

    constructor() ERC20("Fee Token", "FEE") {}

    function mint(address _to, uint256 _value) external {
        _mint(_to, _value);
    }

    function _transfer(
        address _from,
        address _to,
        uint256 _value
    ) internal override {
        uint256 fee = (_value * FEE_BPS) / 10000;
        _burn(_from, fee);
        super._transfer(_from, _to, _value - fee);
    }
}
