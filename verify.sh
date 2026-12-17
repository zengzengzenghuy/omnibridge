#!/usr/bin/env bash
#
# verify.sh — check that the locally built runtime bytecode of ForeignOmnibridge, HomeOmnibridge
# and TokenFactory matches the contracts deployed on-chain.
#
# Runs from a freshly cloned repo with nothing installed: it pins node, yarn, foundry and
# forge-std, installs any of them that are missing or at the wrong version into ./.toolchain,
# then builds and compares.
#
# The mediators can never match the on-chain code byte-for-byte as compiled: they keep the
# bridged-token name suffix (SUFFIX, SUFFIX_SIZE) and, on Ethereum, the WETH router and the
# L1Unwrapper in immutables. solc emits 32 zero bytes at each use site and records the offsets in
# deployedBytecode.immutableReferences; the constructor patches the real values in at deploy
# time. So we write the known values into those placeholder slots and then compare sha256 of
# both runtime bytecodes.
#
# See docs/GLAMSTERDAM_UPGRADE.md ("Why deployed bytecode differs from the local build").
#
# Usage: ./verify.sh [--no-build]
#   ETH_RPC_URL     Ethereum RPC (default: https://ethereum-rpc.publicnode.com)
#   GNOSIS_RPC_URL  Gnosis  RPC  (default: https://rpc.gnosischain.com)

set -euo pipefail
export FOUNDRY_DISABLE_NIGHTLY_WARNING=1
cd "$(dirname "$0")"

# ---------------------------------------------------------------- pinned toolchain
NODE_VERSION=20.19.0
YARN_VERSION=1.22.22
FOUNDRY_VERSION=v1.3.0
FORGE_STD_VERSION=v1.7.6

TOOLCHAIN_DIR="$PWD/.toolchain"

ETH_RPC_URL="${ETH_RPC_URL:-https://ethereum-rpc.publicnode.com}"
GNOSIS_RPC_URL="${GNOSIS_RPC_URL:-https://rpc.gnosischain.com}"

for dep in curl tar git jq xxd; do
  command -v "$dep" >/dev/null 2>&1 || { printf 'missing dependency: %s\n' "$dep" >&2; exit 1; }
done

# sha256sum is coreutils (Linux); shasum is the Perl one shipped on macOS.
if command -v sha256sum >/dev/null 2>&1; then
  SHA256_CMD="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA256_CMD="shasum -a 256"
else
  printf 'missing dependency: sha256sum or shasum\n' >&2; exit 1
fi

# ---------------------------------------------------------------- node
ensure_node() {
  if command -v node >/dev/null 2>&1 && [ "$(node -v)" = "v$NODE_VERSION" ]; then
    echo "==> node v$NODE_VERSION (system)"
    return
  fi

  local os arch dir
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    Linux)  os=linux ;;
    *) echo "unsupported OS for automatic node install: $(uname -s)" >&2; exit 1 ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch=arm64 ;;
    x86_64|amd64)  arch=x64 ;;
    *) echo "unsupported arch for automatic node install: $(uname -m)" >&2; exit 1 ;;
  esac

  dir="$TOOLCHAIN_DIR/node-v$NODE_VERSION-$os-$arch"
  if [ ! -x "$dir/bin/node" ]; then
    echo "==> installing node v$NODE_VERSION into $dir"
    mkdir -p "$TOOLCHAIN_DIR"
    curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-$os-$arch.tar.gz" \
      | tar -xz -C "$TOOLCHAIN_DIR"
  else
    echo "==> node v$NODE_VERSION (.toolchain)"
  fi
  PATH="$dir/bin:$PATH"
  export PATH
}

# ---------------------------------------------------------------- foundry
forge_is_pinned() {
  command -v forge >/dev/null 2>&1 &&
    forge --version 2>/dev/null | grep -q "${FOUNDRY_VERSION#v}"
}

ensure_foundry() {
  if forge_is_pinned; then
    echo "==> foundry $FOUNDRY_VERSION (system)"
    return
  fi

  local dir="$TOOLCHAIN_DIR/foundry"
  PATH="$dir/bin:$PATH"
  export PATH
  if forge_is_pinned; then
    echo "==> foundry $FOUNDRY_VERSION (.toolchain)"
    return
  fi

  echo "==> installing foundry $FOUNDRY_VERSION into $dir"
  mkdir -p "$dir/bin"
  # the installer is pinned to the same tag as the release, not master: master's foundryup
  # is a moving target whose CLI has already changed once. Fetched from raw.githubusercontent
  # rather than foundry.paradigm.xyz so nothing touches shell profiles.
  curl -fsSL "https://raw.githubusercontent.com/foundry-rs/foundry/$FOUNDRY_VERSION/foundryup/foundryup" \
    -o "$dir/bin/foundryup"
  chmod +x "$dir/bin/foundryup"
  # foundryup verifies the downloaded binaries against the release attestation
  FOUNDRY_DIR="$dir" "$dir/bin/foundryup" --install "$FOUNDRY_VERSION" >/dev/null

  forge_is_pinned || { echo "foundry $FOUNDRY_VERSION install failed" >&2; exit 1; }
}

# ---------------------------------------------------------------- project deps
ensure_deps() {
  # solc resolves "@openzeppelin/" to node_modules/ (see remappings in foundry.toml)
  if [ ! -d node_modules/@openzeppelin ]; then
    echo "==> yarn $YARN_VERSION install"
    npx --yes "yarn@$YARN_VERSION" install --ignore-engines --ignore-scripts
  fi
  if [ ! -d lib/forge-std ]; then
    echo "==> forge install forge-std $FORGE_STD_VERSION"
    forge install "foundry-rs/forge-std@$FORGE_STD_VERSION"
  fi
}

ensure_node
ensure_foundry
ensure_deps

# Remappings are part of the metadata hash at the end of the bytecode, and the ones forge detects in
# node_modules vary between setups. Pin the exact list the deployed contracts were compiled with.
export FOUNDRY_AUTO_DETECT_REMAPPINGS=false
export FOUNDRY_REMAPPINGS="@openzeppelin/=node_modules/@openzeppelin/
@solidity-parser/=node_modules/@solidity-parser/
ds-test/=lib/forge-std/lib/ds-test/src/
forge-std/=lib/forge-std/src/
truffle/=node_modules/truffle/
node_modules/prettier-plugin-solidity/:@solidity-parser/parser/=node_modules/prettier-plugin-solidity/node_modules/@solidity-parser/parser/"

# Own output directory: always one full compilation, so AST ids agree across artifacts, and out/ is untouched.
OUT="$TOOLCHAIN_DIR/verify-out"
if [ "${1:-}" != "--no-build" ]; then
  echo "==> forge build"
  forge build contracts -q --force --ast --out "$OUT" --cache-path "$TOOLCHAIN_DIR/verify-cache"
fi

# ---------------------------------------------------------------- comparison
# 32-byte right-padded hex of a utf8 string (how solc lays out a short bytes32)
bytes32_str() {
  local hex
  hex="$(printf '%s' "$1" | xxd -p | tr -d '\n')"
  printf '%s' "$hex"
  printf '%0*d' $((64 - ${#hex})) 0
}

# 32-byte left-padded hex of a decimal number
bytes32_num() { printf '%064x' "$1"; }

# 32-byte left-padded hex of an address
bytes32_addr() { printf '%064s' "$(printf '%s' "${1#0x}" | tr 'A-F' 'a-f')" | tr ' ' 0; }

# AST id of immutable $2 declared in contract $1 (ids change whenever the sources do)
immutable_id() {
  jq -er --arg n "$2" '[.ast | .. | objects
    | select(.nodeType == "VariableDeclaration" and .mutability == "immutable" and .name == $n) | .id]
    | if length == 1 then .[0] else error("immutable \($n) not found") end' "$OUT/$1.sol/$1.json"
}

# splice $3 (64 hex chars) into $1 at byte offset $2
splice() {
  local code="$1" off=$(( $2 * 2 )) val="$3"
  printf '%s%s%s' "${code:0:$off}" "$val" "${code:$((off + 64))}"
}

# sha256 of the 0x-prefixed hex string, i.e. the bytecode exactly as the explorer and the artifact show it.
sha256_hex() { printf '0x%s' "$1" | $SHA256_CMD | cut -d' ' -f1; }

fail=0

# verify <label> <contract> <address> <rpc> [<declaring contract>:<immutable>=<64 hex chars>]...
verify() {
  local name="$1" artifact="$OUT/$2.sol/$2.json" addr="$3" rpc="$4"
  shift 4
  echo
  echo "=== $name  ($addr)"

  local local_code onchain
  local_code="$(jq -r '.deployedBytecode.object' "$artifact" | tr 'A-F' 'a-f')"
  local_code="${local_code#0x}"

  local total; total="$(jq '.deployedBytecode.immutableReferences // {} | length' "$artifact")"
  if [ "$total" -ne "$#" ]; then
    echo "  ! artifact has $total immutables, $# values given" >&2; fail=1; return
  fi

  local zeros arg key val id offs off; zeros="$(printf '%064d' 0)"
  for arg in "$@"; do
    key="${arg%%=*}"; val="${arg#*=}"
    id="$(immutable_id "${key%%:*}" "${key#*:}")"
    offs="$(jq -er --arg id "$id" '.deployedBytecode.immutableReferences[$id][].start' "$artifact")"
    # an immutable has one slot per use site
    for off in $offs; do
      if [ "${local_code:$((off * 2)):64}" != "$zeros" ]; then
        echo "  ! immutable slot @${off} is not zero-filled in the local artifact" >&2
        fail=1; return
      fi
      echo "  patching ${key#*:} @${off}  0x${val}"
      local_code="$(splice "$local_code" "$off" "$val")"
    done
  done

  onchain="$(cast code "$addr" --rpc-url "$rpc" | tr 'A-F' 'a-f')"
  onchain="${onchain#0x}"
  if [ -z "$onchain" ]; then
    echo "  ! no code at $addr" >&2; fail=1; return
  fi

  local h_local h_chain
  h_local="$(sha256_hex "$local_code")"
  h_chain="$(sha256_hex "$onchain")"

  echo "  local  : $(( ${#local_code} / 2 )) bytes  sha256(hex) $h_local"
  echo "  onchain: $(( ${#onchain} / 2 )) bytes  sha256(hex) $h_chain"

  if [ "$h_local" = "$h_chain" ]; then
    echo "  MATCH"
  else
    echo "  MISMATCH"
    fail=1
  fi
}

verify "ForeignOmnibridge (Ethereum)" ForeignOmnibridge \
  0xb2343e1d34250e0b241d8f84894f00147e258584 "$ETH_RPC_URL" \
  "BasicOmnibridge:SUFFIX=$(bytes32_str " from xDai")" \
  "BasicOmnibridge:SUFFIX_SIZE=$(bytes32_num 10)" \
  "ForeignOmnibridge:WETH_OMNIBRIDGE_ROUTER=$(bytes32_addr 0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a)" \
  "ForeignOmnibridge:L1_UNWRAPPER=$(bytes32_addr 0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd)"

verify "HomeOmnibridge (Gnosis)" HomeOmnibridge \
  0x0bE3b7483F728791eb0C6b2370F63b1455b58937 "$GNOSIS_RPC_URL" \
  "BasicOmnibridge:SUFFIX=$(bytes32_str " from Mainnet")" \
  "BasicOmnibridge:SUFFIX_SIZE=$(bytes32_num 13)"

verify "TokenFactory (Ethereum)" TokenFactory 0x35b3d71119b8413a85DcB3680e22E7508dB89495 "$ETH_RPC_URL"
verify "TokenFactory (Gnosis)" TokenFactory 0x35b3d71119b8413a85DcB3680e22E7508dB89495 "$GNOSIS_RPC_URL"

echo
if [ "$fail" -eq 0 ]; then
  echo "OK: all deployed contracts match the local build."
else
  echo "FAILED"
fi
exit "$fail"
