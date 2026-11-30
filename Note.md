# Omnibridge token list (Ethereum → Gnosis Chain): findings and method

Generated 2026-11-30. Output file: `omnibridge_token_list.csv` (same directory).

## What the CSV contains

| Column | Meaning |
| --- | --- |
| `token_name_ethereum` | `name()` read from the Ethereum token contract |
| `token_symbol_ethereum` | `symbol()` read from the Ethereum token contract |
| `token_address_ethereum` | Ethereum token address (checksummed) |
| `token_address_gnosis` | Omnibridge-bridged token on Gnosis Chain (checksummed); empty if not bridged |

758 rows in total:

- **682 bridged tokens**, in the order they were registered on the bridge (oldest first).
- **76 unbridged tokens** from the CoW Swap top 100, appended at the end in rank order, with an empty Gnosis column.

## Findings

- The Home Omnibridge has registered 682 Ethereum-origin tokens, from Gnosis block 11,300,758 up to the snapshot block 49,545,924. No registrations occurred in the last ~1.5M blocks before the snapshot.
- 24 of the top 100 CoW Swap Ethereum tokens are already bridged: USDT, USDC, LINK, WETH, WBTC, UNI, AAVE, DAI, ARB, INJ, PAXG, SHIB, LDO, CRV, crvUSD, stETH, PYUSD, AXS, 1INCH, wstETH, OKB, PHA, EURC, SSV.
- The other 76 are not bridged (e.g. BNB, USD1, cbBTC, PEPE, USDG, ENA, ONDO, USDS, PENDLE, USDe, MORPHO, EIGEN).
- Every event pair matches the bridge's live registry in both directions (0 mismatches), and no Ethereum token was registered twice.

### Caveats

- **DAI and USDC map to the Omnibridge-minted tokens**, not the ones most people use on Gnosis:
  - DAI → `0x44fA8E6f47987339850636F88629646662444217` (not xDAI / WXDAI, which come from the xDAI bridge).
  - USDC → `0xDDAfbb505ad214D7b80b1f830fcCc89B60fb7A83` (not USDC.e).
- **Only Ethereum-origin tokens are included.** Tokens native to Gnosis that were bridged to Ethereum are registered on the Foreign side and are left out.
- **One name is filled in by hand.** `0xFFED56a180f23fD32Bc6A1d8d3c09c283aB594A8` (FL) returns an empty `name()` on Ethereum; the CSV uses "FL", taken from its Gnosis counterpart "FL on xDai".
- **"Top 100" is a point-in-time ranking** and will drift; see below for how it was defined.

## Method

### 1. Ethereum → Gnosis mapping

Source of truth is the Home Omnibridge proxy on Gnosis Chain, `0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d` (Foreign side on Ethereum: `0x88ad09518695c6c3712AC10a214bE5109a655671`).

1. Fetch all `NewTokenRegistered(address indexed nativeToken, address indexed bridgedToken)` logs with `eth_getLogs`.
   - topic0: `0x78d063210f4fb6b4cc932390bb8045fa2465e51349590182dab8b9e84c57a6ee`
   - Range: block 10,000,000 to head, in 2,000,000-block chunks.
   - RPC: `https://rpc.gnosischain.com` accepts these wide ranges. `https://gnosis-rpc.publicnode.com` caps at 50,000 blocks per query.
   - `topics[1]` is the Ethereum token, `topics[2]` the Gnosis token.
2. Verify against live state through Multicall3 (`0xcA11bde05977b3631167028862bE2a173976CA11`, `tryAggregate`) on Gnosis:
   - `bridgedTokenAddress(ethToken)` on the Home Omnibridge must equal the event's bridged token.
   - `nativeTokenAddress(gnosisToken)` must return the Ethereum token.
3. The same `bridgedTokenAddress` call is how the top-100 tokens were checked; a zero address means not bridged.

### 2. Top 100 tokens on CoW Swap Ethereum

CoW Swap's mainnet token-list config is `libs/tokens/src/const/tokensList.json` in `cowprotocol/cowswap`. The lists enabled by default are:

1. `https://files.cow.fi/tokens/CowSwap.json` (curated, 182 Ethereum tokens)
2. `https://files.cow.fi/token-lists/CoinGecko.1.json` ("CoinGecko on Ethereum", 500 tokens, regenerated daily)
3. `https://files.cow.fi/token-lists/CoinGeckoRwa.1.json` (RWA category)

**Definition used:** the first 100 unique addresses of `CoinGecko.1.json`, in list order (snapshot timestamp `2026-11-30T00:03:53.907Z`). The list appears to be ordered by trading volume; I did not confirm the exact sort key.

This is not CoW Protocol's own trading volume. Ranking by that would need Dune or the CoW subgraph, both of which require an API key.

An alternative I tried and dropped: ranking the 182 tokens of `CowSwap.json` by CoinGecko market cap. It leaves out many large tokens that CoW Swap does list (BNB, PEPE, ENA, ONDO…), and 32 of its tokens had no CoinGecko mapping.

### 3. Token names and symbols

`name()` and `symbol()` were read from each Ethereum token contract through Multicall3 on `https://ethereum-rpc.publicnode.com` at the latest block, with a `bytes32` fallback for old-style tokens. All 758 tokens returned a symbol; one returned an empty name (see caveats).

### 4. References that were checked but not used as data sources

- **CoW light demo.** It is in `eez-association/eez-rollup-dashboard` under `demos/cow-light`, not in `eez-association/eez-demos`. Its mainnet catalog (`config/token-catalog.json`) holds 100 Uniswap V2 tokens in alphabetical order (1INCH to GODS), so it is not a top-100 ranking.
- **gnosisscan.io/tokens.** Not used; the bridge contract is the authoritative source for the mapping.

## Reproducing

The scripts were one-off and were not saved to the repo. To rebuild the list:

1. Pull the `NewTokenRegistered` logs as in step 1 and dedupe by Ethereum token.
2. Download `CoinGecko.1.json` and take the first 100 unique addresses.
3. For the union of both sets, call `bridgedTokenAddress` on Gnosis and `name()` / `symbol()` on Ethereum through Multicall3 (batches of 150 calls worked).
4. Write bridged rows first in registration order, then unbridged top-100 rows in rank order.

Tooling used: Python `requests` for the log fetch, Node with the repo's `ethers` v4 for ABI encoding and multicalls.
