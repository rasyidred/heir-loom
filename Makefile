-include .env

.PHONY: all test clean deploy fund help install snapshot format anvil scopefile

DEFAULT_ANVIL_KEY := 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80

NAME=MinimalAccount

# Clean the repo
clean  :; forge clean

# Remove modules
remove :; rm --force .git/index.lock && rm -rf .gitmodules \
			&& rm -rf .git/modules/* && rm -rf lib 	
			&& touch .gitmodules 	
			&& git add . 	
			&& git commit -m "modules" 

# install dependencies, pinned to known-good versions
install:
	forge install foundry-rs/forge-std  \
		&& forge install OpenZeppelin/openzeppelin-contracts \
		&& forge install smartcontractkit/chainlink-brownie-contracts \
		&& forge install eth-infinitism/account-abstraction 

# Obtain ABI in json
abi :
	forge inspect src/$(NAME).sol:$(NAME) abi > $(NAME).json 
	jq '.abi' out/$(NAME).sol/$(NAME).json  > abi$(NAME).json
	rm $(NAME).json 
	@echo "ABI for $(NAME) contract generated in abi$(NAME).json"

# Update Dependencies
update:; forge update

build:; forge build

test :; forge test 

snapshot :; forge snapshot

format :; forge fmt

anvil :; anvil -m 'test test test test test test test test test test test junk' --steps-tracing --block-time 1

# slither is only in venv, hance make sure to run `source .venv/bin/activate`
slither :; slither ./src/$(NAME).sol --config-file slither.config.json --checklist > docs/slither-report.md

scope :; tree ./src/ | sed 's/└/#/g; s/──/--/g; s/├/#/g; s/│ /|/g; s/│/|/g'

scopefile :; @tree ./src/ | sed 's/└/#/g' | awk -F '── ' '!/\.sol$$/ { path[int((length($$0) - length($$2))/2)] = $$2; next } { p = "src"; for(i=2; i<=int((length($$0) - length($$2))/2); i++) if (path[i] != "") p = p "/" path[i]; print p "/" $$2; }' > scope.txt

aderyn :; aderyn . -o ./docs/aderyn-report.md -x test,script,interfaces,token

coverage :; forge coverage --rpc-url $(RPC_ETH) --report lcov && genhtml lcov.info -o report --branch-coverage		

deploy :; forge script script/DeployMinimal.s.sol:DeployMinimal --rpc-url $(RPC_ETH) --broadcast

