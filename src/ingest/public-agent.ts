import { lookup as dnsLookup, type LookupAddress, type LookupOptions } from "node:dns";
import { BlockList, isIP } from "node:net";
import { Agent, buildConnector } from "undici";

/**
 * Соединения только с публичными адресами. Ссылку в fetchText даёт чужая страница или лента, а конвейеры стоят рядом
 * с базами, Ollama и метаданными облака (169.254.169.254).
 *
 * Адрес проверяется в момент соединения, а не до запроса: так проверку проходят и редиректы, и имя, которое DNS
 * первый раз отдал с публичным адресом, а второй раз с внутренним.
 */

const blocked4 = new BlockList();
for (const [net, prefix] of [
  ["0.0.0.0", 8],
  ["10.0.0.0", 8],
  ["100.64.0.0", 10], // CGNAT, в нём Tailscale
  ["127.0.0.0", 8],
  ["169.254.0.0", 16],
  ["172.16.0.0", 12],
  ["192.0.0.0", 24],
  ["192.0.2.0", 24],
  ["192.168.0.0", 16],
  ["198.18.0.0", 15],
  ["198.51.100.0", 24],
  ["203.0.113.0", 24],
  ["224.0.0.0", 3],
] as const)
  blocked4.addSubnet(net, prefix, "ipv4");

// Глобальные адреса IPv6 — 2000::/3. Остальное (::1, fc00::/7, fe80::/10, ::ffff:0:0/96, 64:ff9b::/96) не нужно.
const global6 = new BlockList();
global6.addSubnet("2000::", 3, "ipv6");
// Внутри 2000::/3: Teredo и 6to4 прячут в себе адрес IPv4, 2001:db8::/32 — примеры.
const blocked6 = new BlockList();
blocked6.addSubnet("2001::", 32, "ipv6");
blocked6.addSubnet("2001:db8::", 32, "ipv6");
blocked6.addSubnet("2002::", 16, "ipv6");

export function isPublicAddress(ip: string): boolean {
  const family = isIP(ip);
  if (family === 4) return !blocked4.check(ip, "ipv4");
  if (family === 6) return global6.check(ip, "ipv6") && !blocked6.check(ip, "ipv6");
  return false;
}

type Lookup = (
  hostname: string,
  options: LookupOptions & { all: true },
  callback: (err: NodeJS.ErrnoException | null, addresses: LookupAddress[]) => void,
) => void;

const refusal = (host: string) => new Error(`внутренний адрес запрещён: ${host}`);

/** Параметры — для тестов: им нужен сервер на 127.0.0.1. */
export function createPublicAgent(
  isAllowed: (ip: string) => boolean = isPublicAddress,
  lookup: Lookup = dnsLookup,
): Agent {
  const connect = buildConnector({
    lookup: (hostname, options, callback) => {
      lookup(hostname, { ...options, all: true }, (err, addresses) => {
        const allowed = err ? [] : addresses.filter((a) => isAllowed(a.address));
        if (err || !allowed.length) callback(err ?? refusal(hostname), "", 0);
        else if (options.all) callback(null, allowed);
        else callback(null, allowed[0].address, allowed[0].family);
      });
    },
  });
  return new Agent({
    connect: (options, callback) => {
      // Адрес цифрами net.connect берёт как есть, мимо lookup.
      const host = options.hostname.replace(/^\[|\]$/g, "");
      if (isIP(host) && !isAllowed(host)) callback(refusal(host), null);
      else connect(options, callback);
    },
  });
}
