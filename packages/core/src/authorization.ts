/** Complete byte-preserving authorization over native-owned policy tables.
 * Lengths/counts are exact little-endian words, never hashes or truncated text.
 * Native owns transport storage, JSON parsing, handlers and OS execution.
 */
type NscAuthorizationCommand = { name: Uint8Array; grants: Uint8Array[]; origins: Uint8Array[] };
class NscAuthorizationReader {
  bytes: Uint8Array;
  at: number;
  constructor(bytes: Uint8Array) { this.bytes = bytes; this.at = 8; }
  integer(): number {
    if (this.at > this.bytes.length - 8) throw new Error("truncated authorization length");
    const data = new DataView(this.bytes.buffer, this.bytes.byteOffset, this.bytes.byteLength);
    const low = data.getUint32(this.at, true), high = data.getUint32(this.at + 4, true);
    this.at += 8;
    if (high > 2097151) throw new Error("invalid authorization integer");
    return low + high * 4294967296;
  }
  count(): number {
    const value = this.integer();
    if (value > this.bytes.length - this.at) throw new Error("invalid authorization extent");
    return value;
  }
  field(): Uint8Array {
    const count = this.count(), value = this.bytes.slice(this.at, this.at + count);
    this.at += count;
    return value;
  }
  list(): Uint8Array[] {
    const count = this.count();
    if (count > Math.floor((this.bytes.length - this.at) / 8)) throw new Error("invalid authorization table");
    const values: Uint8Array[] = [];
    for (let i = 0; i < count; i++) values.push(this.field());
    return values;
  }
  commands(): NscAuthorizationCommand[] {
    const count = this.count();
    if (count > Math.floor((this.bytes.length - this.at) / 24)) throw new Error("invalid authorization commands");
    const values: NscAuthorizationCommand[] = [];
    for (let i = 0; i < count; i++) values.push({ name: this.field(), grants: this.list(), origins: this.list() });
    return values;
  }
  finish(): void { if (this.at !== this.bytes.length) throw new Error("trailing authorization bytes"); }
}
function nscAuthorizationEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}
function nscAuthorizationMember(values: Uint8Array[], value: Uint8Array, wildcard: boolean): boolean {
  for (const candidate of values) {
    if (wildcard && candidate.length === 1 && candidate[0] === 42) return true;
    if (nscAuthorizationEqual(candidate, value)) return true;
  }
  return false;
}
function nscAuthorizationGrants(grants: Uint8Array[], required: Uint8Array[]): boolean {
  for (const value of required) if (!nscAuthorizationMember(grants, value, false)) return false;
  return true;
}
function nscAuthorizationPrefix(bytes: Uint8Array, prefix: readonly number[]): boolean {
  if (bytes.length < prefix.length) return false;
  for (let i = 0; i < prefix.length; i++) if (bytes[i] !== prefix[i]) return false;
  return true;
}
/** The byte length of the URL's scheme without its colon (a letter, then
 * letters, digits, "+", "-" or "."), or 0 when it has none. */
function nscAuthorizationScheme(bytes: Uint8Array): number {
  if (bytes.length === 0 || !nscAuthorizationAlpha(bytes[0]!)) return 0;
  for (let i = 1; i < bytes.length; i++) {
    const byte = bytes[i]!;
    if (byte === 58) return i;
    if (!nscAuthorizationAlpha(byte) && !(byte >= 48 && byte <= 57) && byte !== 43 && byte !== 45 && byte !== 46) return 0;
  }
  return 0;
}
function nscAuthorizationAlpha(byte: number): boolean {
  return (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122);
}
function nscAuthorizationLower(byte: number): number {
  return byte >= 65 && byte <= 90 ? byte + 32 : byte;
}
/** Whether bytes[0..length] is `name` (lowercase ASCII) without regard to case. */
function nscAuthorizationSchemeIs(bytes: Uint8Array, length: number, name: readonly number[]): boolean {
  if (length !== name.length) return false;
  for (let i = 0; i < length; i++) if (nscAuthorizationLower(bytes[i]!) !== name[i]) return false;
  return true;
}
/** javascript, data, blob, file, about, zero, and one-letter schemes
 * (Windows drive letters): never external links. */
function nscAuthorizationNeverExternalScheme(bytes: Uint8Array, length: number): boolean {
  return length === 1 || nscAuthorizationSchemeIs(bytes, length, [106, 97, 118, 97, 115, 99, 114, 105, 112, 116]) ||
    nscAuthorizationSchemeIs(bytes, length, [100, 97, 116, 97]) ||
    nscAuthorizationSchemeIs(bytes, length, [98, 108, 111, 98]) ||
    nscAuthorizationSchemeIs(bytes, length, [102, 105, 108, 101]) ||
    nscAuthorizationSchemeIs(bytes, length, [97, 98, 111, 117, 116]) ||
    nscAuthorizationSchemeIs(bytes, length, [122, 101, 114, 111]);
}
function nscAuthorizationHttp(bytes: Uint8Array): number {
  if (nscAuthorizationPrefix(bytes, [104, 116, 116, 112, 115, 58, 47, 47])) return 8;
  if (nscAuthorizationPrefix(bytes, [104, 116, 116, 112, 58, 47, 47])) return 7;
  return 0;
}
/** One external_links entry against a URL, by the rules every host applies
 * (src/platform/external_url_policy.h) and src/security/root.zig states:
 * "*" is every http(s) URL, "scheme:*" every URL of that scheme, an
 * "http(s)://host/path*" prefix the URLs that start with it, and anything
 * else exactly that URL. javascript:, data:, blob:, file:, about:, zero: and
 * one-letter-scheme URLs match nothing. */
function nscAuthorizationExternalEntry(pattern: Uint8Array, url: Uint8Array): boolean {
  const scheme = nscAuthorizationScheme(url);
  if (scheme > 0 && nscAuthorizationNeverExternalScheme(url, scheme)) return false;
  if (pattern.length === 1 && pattern[0] === 42) return scheme > 0 && (nscAuthorizationSchemeIs(url, scheme, [104, 116, 116, 112]) || nscAuthorizationSchemeIs(url, scheme, [104, 116, 116, 112, 115]));
  if (nscAuthorizationEqual(pattern, url)) return true;
  if (pattern.length < 2 || pattern[pattern.length - 1] !== 42) return false;
  if (pattern.length > 2 && pattern[pattern.length - 2] === 58 && nscAuthorizationScheme(pattern) === pattern.length - 2) {
    if (scheme !== pattern.length - 2) return false;
    for (let i = 0; i < scheme; i++) if (nscAuthorizationLower(pattern[i]!) !== nscAuthorizationLower(url[i]!)) return false;
    return true;
  }
  const http = nscAuthorizationHttp(pattern);
  if (http === 0) return false;
  let slash = -1;
  for (let i = http; i < pattern.length - 1; i++) if (pattern[i] === 47) { slash = i; break; }
  if (slash <= http || url.length < pattern.length - 1) return false;
  for (let i = 0; i < pattern.length - 1; i++) if (pattern[i] !== url[i]) return false;
  return true;
}
function nscAuthorizationExternal(action: boolean, allowed: Uint8Array[], url: Uint8Array): boolean {
  if (!action) return false;
  for (const pattern of allowed) if (nscAuthorizationExternalEntry(pattern, url)) return true;
  return false;
}
function nscAuthorizationBridge(enabled: boolean, grants: Uint8Array[], commands: NscAuthorizationCommand[], command: Uint8Array, origin: Uint8Array): boolean {
  if (!enabled) return false;
  for (const candidate of commands) {
    if (!nscAuthorizationEqual(candidate.name, command)) continue;
    return nscAuthorizationGrants(grants, candidate.grants) &&
      (candidate.origins.length === 0 || nscAuthorizationMember(candidate.origins, origin, true));
  }
  return false;
}
function nscvAuthorization(request: Uint8Array): Uint8Array {
  if (request.length < 8 || request[0] !== 88 || request[1] !== 1 || request[2]! > 6) throw new Error("invalid authorization header");
  for (let i = 3; i < 7; i++) if (request[i]! > 1) throw new Error("invalid authorization flag");
  if (request[7] !== 0) throw new Error("invalid authorization reserve");
  const mode = request[2]!, reader = new NscAuthorizationReader(request);
  const result = new Uint8Array(16), out = new DataView(result.buffer);
  out.setUint32(0, 1, true); out.setUint32(4, mode, true);
  let allowed = false, error = 0;
  if (mode === 0) {
    const grants = reader.list(), required = reader.field();
    allowed = nscAuthorizationMember(grants, required, false);
  } else if (mode === 1) {
    const grants = reader.list(), required = reader.list();
    allowed = nscAuthorizationGrants(grants, required);
  } else if (mode === 2) {
    const origins = reader.list(), origin = reader.field();
    allowed = nscAuthorizationMember(origins, origin, true);
  } else if (mode === 3 || mode === 6) {
    const urls = reader.list(), url = reader.field();
    if (mode === 6) {
      const limit = reader.integer();
      if (url.length === 0) error = 1;
      else if (url.length > limit) error = 2;
      else {
        const scheme = nscAuthorizationScheme(url);
        if (scheme === 0 || nscAuthorizationNeverExternalScheme(url, scheme)) error = 1;
        else for (const byte of url) if (byte <= 32 || byte === 127) { error = 1; break; }
      }
    }
    allowed = error === 0 && nscAuthorizationExternal(request[3] === 1, urls, url);
    if (mode === 6 && error === 0 && !allowed) error = 3;
  } else if (mode === 4) {
    const grants = reader.list(), commands = reader.commands(), command = reader.field(), origin = reader.field();
    allowed = nscAuthorizationBridge(request[3] === 1, grants, commands, command, origin);
  } else {
    const security = reader.list(), grants = reader.list(), commands = reader.commands(), origins = reader.list();
    const command = reader.field(), origin = reader.field(), permission = reader.field();
    if (request[3] === 1) allowed = nscAuthorizationBridge(true, security.length > 0 ? security : grants, commands, command, origin);
    else if (request[4] === 1 && request[5] === 1 && nscAuthorizationMember(origins, origin, true)) {
      allowed = security.length === 0 || nscAuthorizationMember(security, permission, false) ||
        nscAuthorizationMember(security, new Uint8Array([119, 105, 110, 100, 111, 119]), false);
    }
  }
  reader.finish(); out.setUint32(8, allowed ? 1 : 0, true); out.setUint32(12, error, true);
  return result;
}
