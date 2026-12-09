"use strict";

const RPC = "https://rpc-test.qday.info";
const EXPLORER = "https://explorer-test.qday.info";
const CHAIN = 44005n;
const RAIL = "0x3894926b4ce70fb023d53acb44bf500578b6dc7c";
const USD = "0x456569838f1d43009a91eba4263147afd7233483";
const ORIGINAL = "0x4653204784964fe1facd72ffb6ab80952d5cf4c4";
const ORIGINAL_TX = "0x35b1697e3a92e382f66f5d16a47b21aea3067263825f15ded227e33e0608f326";
const ASSET = "(address token,uint256 id,uint256 amount)";
const railAbi = [
  "function protocolFeeBps() view returns (uint256)",
  "function adapterAllowed(address) view returns (bool)",
  "function plans(uint256,uint256) view returns (uint16 feeBps,bool active)",
  "function viewBot(uint256) view returns ((address owner,address botKey,address feeRecipient,uint32 planCount,bool active,bool statsEnabled))",
  "function authorizations(address,uint256) view returns (address paymentToken,uint64 expiresAt,uint8 mode,bool allowAnyAsset,uint256 remainingBudget,uint256 maxPricePerBuy)",
  "function authorizeBot(uint256,(address,uint64,uint8,bool,uint256,uint256),uint256[],address[])",
  "function acceptedPlans(address,uint256,uint256) view returns (uint64 version,uint16 feeBps)",
  "function authorizationVersion(address,uint256) view returns (uint64)",
  "function allowedAssetVersion(address,uint256,address) view returns (uint64)",
  `function buy((address user,uint256 botId,uint256 planId,address adapter,address paymentToken,${ASSET} asset),uint256,bytes)`,
];
const marketAbi = [
  "function rail() view returns(address)", "function currency() view returns(address)",
  "function collection() view returns(address)", "function tokenId() view returns(uint256)",
  "function askingPrice() view returns(uint256)", "function seller() view returns(address)",
  "function closed() view returns(bool)",
];
const tokenAbi = [
  "function allowance(address,address) view returns(uint256)",
  "function balanceOf(address) view returns(uint256)",
  "function approve(address,uint256) returns(bool)",
];
const read = new ethers.JsonRpcProvider(RPC, Number(CHAIN), { batchMaxCount: 1 });
const core = new ethers.Contract(RAIL, railAbi, read);
const token = new ethers.Contract(USD, tokenAbi, read);
const el = (id) => document.getElementById(id);
const same = (a, b) => a?.toLowerCase() === b?.toLowerCase();
const fmt = (n) => `${ethers.formatUnits(n, 6)} tUSD8`;
const short = (address) => `${address.slice(0, 8)}…${address.slice(-4)}`;
const params = new URLSearchParams(location.search);
const marketAddress = params.get("market") || ORIGINAL;
const historical = same(marketAddress, ORIGINAL);
const wallet = window.rabby || window.ethereum?.providers?.find((provider) => provider.isRabby) || window.ethereum;
let data;
let account;
let busy = false;

function showReceipt(hash) {
  el("receipt").href = `${EXPLORER}/tx/${hash}`;
  el("receipt").hidden = false;
}

function updateButtons() {
  const buyer = el("buyer").value.trim();
  el("authorize").disabled = busy || !account || !data || data.closed ||
    !same(account, buyer) || same(buyer, data.seller);
  el("buy").disabled = busy || !account || !data || data.closed || !data.bot.active ||
    !same(account, data.bot.botKey) || !ethers.isAddress(buyer) || same(buyer, data.seller);
  el("connect").disabled = busy;
}

async function load() {
  if (!ethers.isAddress(marketAddress)) throw new Error("Enter a valid adapter address.");
  if (!(await core.adapterAllowed(marketAddress))) throw new Error("BotRail has not approved this adapter.");
  const market = new ethers.Contract(marketAddress, marketAbi, read);
  const [rail, currency, collection, id, price, closed, seller, bot, plan, bps] = await Promise.all([
    market.rail(), market.currency(), market.collection(), market.tokenId(), market.askingPrice(),
    market.closed(), market.seller(), core.viewBot(1), core.plans(1, 0), core.protocolFeeBps(),
  ]);
  if (!same(rail, RAIL) || !same(currency, USD)) throw new Error("This adapter uses a different rail or currency.");
  const nft = new ethers.Contract(collection, ["function ownerOf(uint256) view returns(address)"], read);
  const owner = await nft.ownerOf(id);
  const service = price * plan.feeBps / 10_000n;
  const protocol = price * bps / 10_000n;
  const total = price + service + protocol;
  data = { collection, id, price, closed, seller, bot, total, active: plan.active && bot.active };
  el("token-id").textContent = id;
  el("owner").textContent = short(owner);
  el("owner").title = owner;
  el("state").textContent = historical ? "Completed demo" : closed ? "Closed" : "Available";
  el("trade-form").hidden = closed;
  if (!historical) {
    el("price").textContent = fmt(price);
    el("service").textContent = fmt(service);
    el("protocol").textContent = fmt(protocol);
    el("total").textContent = fmt(total);
    document.querySelector(".total dt").textContent = "Maximum debit";
    el("budget-label").textContent = "Authorization budget";
    el("budget").textContent = fmt(total);
  }
  updateButtons();
}

async function aevumSigner() {
  if (!wallet) throw new Error("Open this page with Rabby or another browser wallet.");
  const chainId = ethers.toQuantity(CHAIN);
  if (await wallet.request({ method: "eth_chainId" }) !== chainId) {
    try {
      await wallet.request({ method: "wallet_switchEthereumChain", params: [{ chainId }] });
    } catch (error) {
      if (Number(error.code) !== 4902) throw error;
      await wallet.request({ method: "wallet_addEthereumChain", params: [{
        chainId, chainName: "QDay Aevum Testnet", rpcUrls: [RPC], blockExplorerUrls: [EXPLORER],
        nativeCurrency: { name: "Test QDAY", symbol: "tQDAY", decimals: 18 },
      }] });
    }
  }
  if (BigInt(await wallet.request({ method: "eth_chainId" })) !== CHAIN) {
    throw new Error("Switch the wallet to QDay Aevum (44005).");
  }
  const provider = new ethers.BrowserProvider(wallet);
  return provider.getSigner();
}

function setAccount(next) {
  const old = account;
  account = next;
  el("connect").textContent = account ? short(account) : "Connect wallet";
  if (data && account && !same(account, data.bot.botKey) && !same(account, data.seller) &&
      (!el("buyer").value || same(el("buyer").value.trim(), old))) el("buyer").value = account;
  updateButtons();
}

async function run(action) {
  if (busy) return;
  busy = true;
  updateButtons();
  try { await action(); }
  catch (error) { el("status").textContent = error.shortMessage || error.message; }
  finally { busy = false; updateButtons(); }
}

el("connect").onclick = () => run(async () => {
  if (!wallet) throw new Error("Open this page with Rabby or another browser wallet.");
  await wallet.request({ method: "eth_requestAccounts" });
  const signer = await aevumSigner();
  setAccount(await signer.getAddress());
  el("status").textContent = "Wallet connected on Aevum.";
});
wallet?.on?.("accountsChanged", (accounts) => setAccount(accounts[0]));
el("buyer").oninput = updateButtons;

el("listing-form").onsubmit = (event) => {
  event.preventDefault();
  const market = el("market").value.trim();
  if (!ethers.isAddress(market)) { el("status").textContent = "Enter a valid adapter address."; return; }
  location.search = new URLSearchParams({ market: market.toLowerCase() }).toString();
};

el("authorize").onclick = () => run(async () => {
  await load();
  const buyer = el("buyer").value.trim();
  const signer = await aevumSigner();
  if (data.closed || !data.active || same(buyer, data.seller) || !same(await signer.getAddress(), buyer)) {
    throw new Error("Connect the buyer wallet and use an active listing.");
  }
  if (await token.balanceOf(buyer) < data.total) throw new Error("Buyer has insufficient tUSD8.");
  if (await token.allowance(buyer, RAIL) !== data.total) {
    el("status").textContent = "Confirm the exact tUSD8 allowance in your wallet.";
    await (await token.connect(signer).approve(RAIL, data.total)).wait();
  }
  el("status").textContent = "Confirm the limited bot authorization in your wallet.";
  await (await core.connect(signer).authorizeBot(
    1, [USD, 0, 1, false, data.total, data.price], [0], [data.collection],
  )).wait();
  el("status").textContent = "Authorized. Switch to the bot wallet to execute.";
});

el("buy").onclick = () => run(async () => {
  await load();
  const buyer = ethers.getAddress(el("buyer").value.trim());
  const signer = await aevumSigner();
  if (data.closed || !data.active || same(buyer, data.seller) || !same(await signer.getAddress(), data.bot.botKey)) {
    throw new Error("Use the registered bot wallet and an active listing.");
  }
  const [auth, allowance, version, plan, assetVersion] = await Promise.all([
    core.authorizations(buyer, 1), token.allowance(buyer, RAIL),
    core.authorizationVersion(buyer, 1), core.acceptedPlans(buyer, 1, 0),
    core.allowedAssetVersion(buyer, 1, data.collection),
  ]);
  if (auth.mode !== 1n || !same(auth.paymentToken, USD) || auth.remainingBudget < data.total ||
      auth.maxPricePerBuy < data.price || allowance < data.total || plan.version !== version ||
      (!auth.allowAnyAsset && assetVersion !== version)) {
    throw new Error("Authorize this buyer and collection before executing.");
  }
  el("status").textContent = "Confirm the bot purchase in your wallet.";
  const receipt = await (await core.connect(signer).buy(
    [buyer, 1, 0, marketAddress, USD, [data.collection, data.id, 1]], data.total, "0x",
  )).wait();
  showReceipt(receipt.hash);
  sessionStorage.setItem(`purchase:${marketAddress.toLowerCase()}`, receipt.hash);
  await load();
  const after = await core.authorizations(buyer, 1);
  el("budget-label").textContent = "Budget remaining";
  el("budget").textContent = fmt(after.remainingBudget);
  document.querySelector(".total dt").textContent = "Total paid";
  el("status").textContent = "Purchase confirmed on Aevum.";
});

if (historical) showReceipt(ORIGINAL_TX);
else {
  el("state").textContent = "Checking listing";
  for (const id of ["owner", "price", "service", "protocol", "total", "budget"]) el(id).textContent = "—";
  const cached = sessionStorage.getItem(`purchase:${marketAddress.toLowerCase()}`);
  if (cached && /^0x[0-9a-f]{64}$/i.test(cached)) showReceipt(cached);
}
load().then(() => {
  el("status").textContent = historical ? "Original Aevum demo purchase." :
    data.closed ? "This listing is closed." : "Connect the buyer wallet to authorize the bot.";
}).catch((error) => {
  el("status").textContent = historical ? "Live chain check unavailable. Open the recorded transaction above." :
    error.shortMessage || error.message;
});
