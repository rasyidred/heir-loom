// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {SmartAccount} from "../src/ethereum/SmartAccount.sol";
import {HelperConfig} from "./HelperConfig.s.sol";

contract DeploySmartAccount is Script {
    function run() public {}

    function deploySmartAccount()
        public
        returns (HelperConfig, SmartAccount)
    {
        HelperConfig helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();

        vm.startBroadcast(config.account);
        SmartAccount smartAccount = new SmartAccount(config.entryPoint);
        smartAccount.transferOwnership(config.account);
        vm.stopBroadcast();

        return (helperConfig, smartAccount);
    }
}
