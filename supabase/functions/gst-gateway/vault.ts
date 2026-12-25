// Encryption of provider credentials (AES-256-GCM). The key is the server secret GST_CREDENTIALS_KEY; the database only ever holds "v1.<iv>.<data>".
const b64 = (b: Uint8Array) => { let s = ''; for (const x of b) s += String.fromCharCode(x); return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''); };
const raw = (s: string) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));
export const goodKey = (k?: string) => { try { return !!k && raw(k.trim()).length === 32; } catch { return false; } };
const key = (k: string) => crypto.subtle.importKey('raw', raw(k.trim()), 'AES-GCM', false, ['encrypt', 'decrypt']);
/** `owner` ties the text to one GSTIN, service and environment: copied to another connection it cannot be read. */
export async function seal(k: string, owner: string, text: string): Promise<string> { const iv = crypto.getRandomValues(new Uint8Array(12)); const d = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: new TextEncoder().encode(owner) }, await key(k), new TextEncoder().encode(text)); return `v1.${b64(iv)}.${b64(new Uint8Array(d))}`; }
export async function open(k: string, owner: string, sealed: string): Promise<string> { const [v, iv, d] = sealed.split('.'); if (v !== 'v1' || !d) throw new Error('Unknown format'); return new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: raw(iv), additionalData: new TextEncoder().encode(owner) }, await key(k), raw(d))); }
