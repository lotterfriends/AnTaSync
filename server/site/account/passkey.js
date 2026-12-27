// Asks the browser for passkeys, and puts its answers into the form that the server expects.
import { fromBase64url, toBase64url } from './vault.js';

/** They belong to a name, so there are none for an IP address. */
export const canUsePasskeys = 'PublicKeyCredential' in window && !/^[\d.]+$|:/.test(location.hostname);

const listOf = (credentialIds) => credentialIds.map((id) => ({ type: 'public-key', id: fromBase64url(id) }));

export async function usePasskey(challenge, credentialIds) {
  const { rawId, response } = await navigator.credentials.get({
    publicKey: { challenge: fromBase64url(challenge), allowCredentials: listOf(credentialIds), userVerification: 'required' },
  });
  return {
    credentialId: toBase64url(rawId),
    clientData: toBase64url(response.clientDataJSON),
    authenticatorData: toBase64url(response.authenticatorData),
    signature: toBase64url(response.signature),
  };
}

/** `known` are the ids of those that are there already. */
export async function makePasskey(challenge, vaultId, email, known) {
  const { rawId, response } = await navigator.credentials.create({
    publicKey: {
      challenge: fromBase64url(challenge),
      rp: { name: 'AnTaSync' },
      user: { id: new TextEncoder().encode(vaultId), name: email, displayName: email },
      // ES256, EdDSA and RS256.
      pubKeyCredParams: [-7, -8, -257].map((alg) => ({ type: 'public-key', alg })),
      excludeCredentials: listOf(known),
      authenticatorSelection: { residentKey: 'preferred', userVerification: 'required' },
    },
  });
  return {
    credentialId: toBase64url(rawId),
    clientData: toBase64url(response.clientDataJSON),
    authenticatorData: toBase64url(response.getAuthenticatorData()),
    publicKey: toBase64url(response.getPublicKey()),
  };
}
