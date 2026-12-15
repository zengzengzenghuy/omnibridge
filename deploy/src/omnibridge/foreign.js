const { web3Foreign, deploymentAddress } = require('../web3')
const { deployContract, upgradeProxy, transferOwnership, allowTokenFactoryDeployer } = require('../deploymentUtils')
const { EternalStorageProxy, ForeignOmnibridge, PermittableToken, TokenFactory } = require('../loadContracts')
const {
  FOREIGN_TOKEN_FACTORY,
  FOREIGN_ERC677_TOKEN_IMAGE,
  FOREIGN_BRIDGE_OWNER,
  FOREIGN_TOKEN_NAME_SUFFIX,
  FOREIGN_WETH_OMNIBRIDGE_ROUTER,
  FOREIGN_L1_UNWRAPPER,
} = require('../loadEnv')
const { ZERO_ADDRESS } = require('../constants')

async function deployForeign() {
  let nonce = await web3Foreign.eth.getTransactionCount(deploymentAddress)

  console.log('\n[Foreign] Deploying Bridge Mediator storage\n')
  const foreignBridgeStorage = await deployContract(EternalStorageProxy, [], {
    network: 'foreign',
    nonce: nonce++,
  })
  console.log('[Foreign] Bridge Mediator Storage: ', foreignBridgeStorage.options.address)

  let tokenFactory = FOREIGN_TOKEN_FACTORY
  if (!tokenFactory) {
    let foreignTokenImage = FOREIGN_ERC677_TOKEN_IMAGE
    if (!foreignTokenImage) {
      console.log('\n[Foreign] Deploying new ERC677 token image')
      const chainId = await web3Foreign.eth.getChainId()
      const erc677token = await deployContract(PermittableToken, ['', '', 0, chainId], {
        network: 'foreign',
        nonce: nonce++,
      })
      foreignTokenImage = erc677token.options.address
      console.log('\n[Foreign] New ERC677 token image has been deployed: ', foreignTokenImage)
    } else {
      console.log('\n[Foreign] Using existing ERC677 token image: ', foreignTokenImage)
    }
    console.log('\n[Foreign] Deploying new token factory')
    // Owned by the deployment account first, so it can allow the mediator, then handed to the bridge owner
    const factory = await deployContract(TokenFactory, [deploymentAddress, foreignTokenImage], {
      network: 'foreign',
      nonce: nonce++,
    })
    tokenFactory = factory.options.address
    console.log('\n[Foreign] New token factory has been deployed: ', tokenFactory)
    nonce = await allowTokenFactoryDeployer({
      factory,
      mediator: foreignBridgeStorage.options.address,
      nonce,
      network: 'foreign',
    })
    await transferOwnership({ contract: factory, newOwner: FOREIGN_BRIDGE_OWNER, nonce: nonce++, network: 'foreign' })
  } else {
    console.log('\n[Foreign] Using existing token factory: ', tokenFactory)
    const factory = new web3Foreign.eth.Contract(TokenFactory.abi, tokenFactory)
    nonce = await allowTokenFactoryDeployer({
      factory,
      mediator: foreignBridgeStorage.options.address,
      nonce,
      network: 'foreign',
    })
  }

  console.log('\n[Foreign] Deploying Bridge Mediator implementation with the following parameters:')
  // The WETH router is built on top of the mediator, so a fresh deployment usually has none yet (zero address).
  // Once it exists, upgrade to an implementation built with it (script/UpgradeOmnibridge.s.sol).
  // Same for the L1Unwrapper.
  const wethRouter = FOREIGN_WETH_OMNIBRIDGE_ROUTER || ZERO_ADDRESS
  const l1Unwrapper = FOREIGN_L1_UNWRAPPER || ZERO_ADDRESS
  console.log(`    TOKEN_NAME_SUFFIX: ${FOREIGN_TOKEN_NAME_SUFFIX}`)
  console.log(`    WETH_OMNIBRIDGE_ROUTER: ${wethRouter}`)
  console.log(`    L1_UNWRAPPER: ${l1Unwrapper}\n`)
  const foreignBridgeImplementation = await deployContract(
    ForeignOmnibridge,
    [FOREIGN_TOKEN_NAME_SUFFIX, wethRouter, l1Unwrapper],
    {
      network: 'foreign',
      nonce: nonce++,
    }
  )
  console.log('[Foreign] Bridge Mediator Implementation: ', foreignBridgeImplementation.options.address)

  console.log('\n[Foreign] Hooking up Mediator storage to Mediator implementation')
  await upgradeProxy({
    network: 'foreign',
    proxy: foreignBridgeStorage,
    implementationAddress: foreignBridgeImplementation.options.address,
    version: '1',
    nonce: nonce++,
  })

  console.log('\nForeign part of OMNIBRIDGE has been deployed\n')
  return {
    foreignBridgeMediator: { address: foreignBridgeStorage.options.address },
    tokenFactory: { address: tokenFactory },
  }
}

module.exports = deployForeign
