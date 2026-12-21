'use strict'
// Host selection for the Stage 1 and 1B acceptance suites. WorkerHost arrives in Step 4; until then only
// InProcessHost is selectable. Keeping construction behind this seam lets the same suites run on either host
// without a direct dependency on a concrete constructor.

const AVAILABLE = ['inprocess']

function hostUnderTest() {
  const name = String(process.env.VERA_HOST || 'inprocess').toLowerCase()
  if (!AVAILABLE.includes(name)) {
    throw Error('VERA_HOST=' + name + ' is not available until Step 4; use inprocess')
  }
  return name
}

// `construct` receives the suite's own host class so each suite keeps its loader and platform stubs.
function createHost(InProcessHost, ...args) {
  hostUnderTest()
  return new InProcessHost(...args)
}

module.exports = { hostUnderTest, createHost }
