import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'

function sha256Of(payload: string, label: string): string {
  try {
    let digest = cryptoFramework.createMd('SHA256')
    digest.updateSync({ data: payload.length === 0 ? new Uint8Array(0) : new util.TextEncoder().encodeInto(payload) })
    let hex = ''
    for (let byte of digest.digestSync().data) { hex += byte.toString(16).padStart(2, '0') }
    return 'sha256:' + hex
  } catch (error) {
    throw new Error('Could not compute ' + label + ': ' + (error as Error).message)
  }
}

export function stateDigestOf(payload: string): string {
  return sha256Of(payload, 'widget state digest')
}

export function programHashOf(vbc2: string): string {
  return sha256Of(vbc2, 'program hash')
}
