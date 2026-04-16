// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {HeirloomAccount} from "../src/ethereum/HeirloomAccount.sol";
import {HelperConfig} from "./HelperConfig.s.sol";

contract DeployHeirloom is Script {
    function run() public {}

    /// @notice Deploys a HeirloomAccount and transfers ownership to the configured deployer account.
    /// @return helperConfig The HelperConfig instance used for network configuration.
    /// @return heirloom The deployed HeirloomAccount contract.
    function deployHeirloom() public returns (HelperConfig, HeirloomAccount) {
        HelperConfig helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();

        vm.startBroadcast(config.account);
        HeirloomAccount heirloom = new HeirloomAccount(config.entryPoint);
        heirloom.transferOwnership(config.account);
        vm.stopBroadcast();

        return (helperConfig, heirloom);
    }
}
