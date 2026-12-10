# BotRail

BotRail lets an NFT trading bot pay a seller and collect service fees in the same transaction. The buyer selects a plan and authorizes a currency, collection and spending limit. The bot executes through an approved marketplace adapter. BotRail enforces the limit and distributes the payment in tUSD8 on QDay Aevum.

[Interactive demo](https://lumecather.github.io/botrail/) · [Video walkthrough](https://youtu.be/vVlQzTpdds8) · [Browser purchase receipt](https://explorer-test.qday.info/tx/0x56debfc182930388cdb20df88d963d332a5285647be86a29c12663e18e510524)

## What ran on Aevum

The registered bot bought Demo NFT #42. The buyer spent **0.515 tUSD8** from a **0.60 tUSD8** budget. The sale price was **0.50 tUSD8**, the service fee **0.01 tUSD8**, and the protocol fee **0.005 tUSD8**. The seller, service fee recipient and protocol owner shared one address for this deployment. The transaction contains separate transfers for the three amounts.

The browser demo also completed a [second purchase through Rabby](https://explorer-test.qday.info/tx/0x56debfc182930388cdb20df88d963d332a5285647be86a29c12663e18e510524). The buyer spent **0.2575 tUSD8** and received NFT #42 from a fresh collection. The transaction paid **0.25 tUSD8** to the seller, **0.005 tUSD8** in service fees, and **0.0025 tUSD8** in protocol fees.

| Contract | Aevum testnet address |
|---|---|
| BotRail | [`0x3894926B4ce70Fb023d53Acb44bf500578B6dC7c`](https://explorer-test.qday.info/address/0x3894926B4ce70Fb023d53Acb44bf500578B6dC7c) |
| Original demo marketplace | [`0x4653204784964fe1FaCD72fFB6ab80952D5Cf4C4`](https://explorer-test.qday.info/address/0x4653204784964fe1FaCD72fFB6ab80952D5Cf4C4) |
| Original demo NFT | [`0xF5086EFeF4f4f2bA5cf3E8fd0121b91D6287E979`](https://explorer-test.qday.info/address/0xF5086EFeF4f4f2bA5cf3E8fd0121b91D6287E979) |
| tUSD8 | [`0x456569838f1d43009A91ebA4263147Afd7233483`](https://explorer-test.qday.info/address/0x456569838f1d43009A91ebA4263147Afd7233483) |

## Judge walkthrough

1. Open the public demo. **Verify settlement** reads the actual Aevum receipt and checks the buyer debit, NFT delivery, seller payment, and both fee transfers.
2. Select **Test a lower spend cap**. The page asks the Aevum RPC to replay the original call against the state before the purchase. It then repeats the read-only call with a cap one minimum unit below the required debit and checks for `LimitExceeded`. This requires historical state from the RPC. If the RPC lacks that state, the page reports it and the receipt remains independently verifiable.
3. Use the video to see the buyer approvals, the bot wallet executing the trade, and the final on-chain result. To submit a new trade, use the testnet instructions below with your own signers.

## Reproduce the testnet demo with your own wallets

Install Foundry and clone this repository with `git clone --recurse-submodules https://github.com/lumecather/botrail.git`. Use a seller wallet and a separate buyer wallet on Aevum (chain ID `44005`). Both need tQDAY for gas. The buyer needs at least **0.515 tUSD8** for a fresh deployment using `DeployAevum.s.sol`.

From the repository root, import the seller into a local encrypted Foundry keystore and deploy. `SELLER` is the seller's public address. This example uses the seller as the demo bot key and fee recipient.

```bash
cast wallet import botrail-seller --interactive
read -rp 'Seller address: ' SELLER
forge script script/DeployAevum.s.sol:DeployAevum \
  --sig 'deploy(address,address)' "$SELLER" "$SELLER" \
  --rpc-url https://rpc-test.qday.info --account botrail-seller --sender "$SELLER" \
  --optimize --legacy --broadcast --slow
python3 -m http.server 8080 --bind 127.0.0.1 --directory docs
```

Open `http://127.0.0.1:8080/?rail=<BotRail>&market=<Market>` with the two addresses printed by Forge. Verify both addresses against your own deployment before approving spend. A custom core address is accepted on loopback only. The hosted demo uses the published core.

1. Connect the buyer. Set the budget to **0.50 tUSD8** and click **Authorize bot**. The page asks for an ERC-20 allowance equal to the quote and a separate BotRail budget.
2. Click **Simulate purchase**. BotRail rejects the **0.515 tUSD8** trade because it exceeds the budget. The simulation sends no transaction.
3. Change the budget to **0.515 tUSD8**, authorize again, and simulate. Switch to the seller/bot wallet and click **Execute as bot**. Verify that NFT #42 reached the buyer and that the remaining budget is zero.

### Open a new listing on the original project deployment

The default page shows the executed trade and its explorer link. Open **another demo listing** to run a fresh purchase with the deployment's test wallets.

1. As the deployment owner, run the script below and paste the printed **Market** address into the page.
2. Connect the buyer wallet on Aevum. Enter its address and click **Authorize bot**. Confirm the exact tUSD8 allowance and the limited authorization. The buyer needs at least **0.2575 tUSD8** and both wallets need tQDAY for gas.
3. Switch the selected account in the wallet to the registered bot key. Keep the buyer address in the form. Click **Execute as bot** and confirm the transaction. The page shows the new owner, the remaining authorization budget and a transaction link.

```bash
forge script script/OpenDemoListing.s.sol:OpenDemoListing \
  --rpc-url https://rpc-test.qday.info --account botrail-seller \
  --sender 0x0863afFcEDa9c4caa097254aD7AD4E4bc4A7a422 \
  --optimize --legacy --broadcast --slow
```

The script deploys a new collection and listing at **0.25 tUSD8**. Each demo adapter represents a single sale. The page talks to Aevum over JSON-RPC and the browser wallet signs locally.

## Architecture

```mermaid
flowchart LR
    U[Buyer wallet] -->|ERC-20 allowance and restricted authorization| R[BotRail]
    B[Registered bot key] -->|buy with maximum debit| R
    R -->|Quote and purchase| M[Approved adapter]
    M -->|Transfer NFT| U
    M -->|Pay listing price| S[Seller]
    R -->|Pay fees and emit trade event| F[Service and protocol]
```

- `BotRail.sol` tracks bot plans, versioned user authorizations and spending limits. A bot purchase checks the caller, active plan, approved adapter and asset restriction before spending. Service and protocol fees are paid in the settlement currency.
- `DemoMarketAdapter.sol` provides a fixed-price NFT listing. It validates the asset, currency and price and fills orders from the authorized BotRail instance.
- `test/` includes Foundry tests for bot management, purchases, sales, mandate lifecycle and the demo marketplace.
- `docs/` hosts the static demo. In GitHub Pages settings, publish the `/docs` folder from `main`.

## Build and test

```bash
git submodule update --init --recursive
forge build --optimize
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --optimize -vv
```

For a quick, wallet-free check of the registry, purchase, and authorization invariants:

```bash
FOUNDRY_INVARIANT_RUNS=16 FOUNDRY_INVARIANT_DEPTH=32 FOUNDRY_INVARIANT_FAIL_ON_REVERT=true \
  forge test --match-contract BotRailInvariantTest --optimize -vv
```

## Integration and limits

- **Wallet and API.** The static frontend reads Aevum JSON-RPC and uses the connected browser wallet for signatures. A bot can call `BotRail.buy(trade, maxTotal, order)` directly. This adapter identifies its listing by contract address, so `order` is empty (`0x`). Examples and ABI calls are in `docs/app.js` and `script/DeployAevum.s.sol`.
- **Controls.** The core checks the registered key, accepted plan, approved adapter and user policy. Limited mode can constrain the settlement currency, collections, price, budget and expiry. `revokeBot` removes the BotRail authorization. ERC-20 allowances can be revoked separately in the token contract.
- **Demo scope.** The fixed-price adapter has one listing per deployment. The hosted flow uses an EOA bot key and tests a single NFT purchase with tUSD8. The Foundry suite also exercises sales, revocation and mandate handling.
- **Roadmap.** Validate the fee model with a bot operator, integrate the marketplace that operator uses, and review production adapter and key-management risks before handling real funds.

The demo targets Aevum testnet (chain ID 44005) and uses Solidity 0.8.24, Foundry and OpenZeppelin Contracts v5.0.2 (MIT). The website bundles ethers under its MIT license in `docs/vendor/`.
