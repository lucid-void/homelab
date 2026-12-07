// Currency converter slot for Degoog: "10 dollars to eur", "€50 in usd",
// "100 usd", "gbp to chf". Rates are the ECB reference rates via Frankfurter
// (no key, updated once per working day), so the cache can be generous.
// Shipped from git as a ConfigMap (see the kustomization.yml next to it).

const API = "https://api.frankfurter.dev/v1/latest";
const CACHE_MS = 60 * 60 * 1000;
const MAX_QUERY_LEN = 60;

let enabled = true;
let defaultTarget = "EUR";

// Every currency Frankfurter publishes (GET /v1/currencies).
const CODES = new Set(
  "AUD BRL CAD CHF CNY CZK DKK EUR GBP HKD HUF IDR ILS INR ISK JPY KRW MXN MYR NOK NZD PHP PLN RON SEK SGD THB TRY USD ZAR".split(
    " ",
  ),
);

const ALIASES = {
  $: "USD", "us$": "USD", dollar: "USD", dollars: "USD", buck: "USD", bucks: "USD",
  "us dollar": "USD", "us dollars": "USD", "american dollar": "USD", "american dollars": "USD",
  "€": "EUR", euro: "EUR", euros: "EUR",
  "£": "GBP", pound: "GBP", pounds: "GBP", quid: "GBP", sterling: "GBP",
  "british pound": "GBP", "british pounds": "GBP",
  "¥": "JPY", yen: "JPY", "japanese yen": "JPY",
  yuan: "CNY", rmb: "CNY", renminbi: "CNY",
  franc: "CHF", francs: "CHF", "swiss franc": "CHF", "swiss francs": "CHF",
  "c$": "CAD", "canadian dollar": "CAD", "canadian dollars": "CAD",
  "a$": "AUD", "australian dollar": "AUD", "australian dollars": "AUD",
  "nz$": "NZD", "new zealand dollar": "NZD", "new zealand dollars": "NZD",
  "hk$": "HKD", "hong kong dollar": "HKD", "hong kong dollars": "HKD",
  "singapore dollar": "SGD", "singapore dollars": "SGD",
  "₹": "INR", rupee: "INR", rupees: "INR",
  "₩": "KRW", won: "KRW",
  zloty: "PLN", "złoty": "PLN", "zł": "PLN",
  forint: "HUF", "czech crown": "CZK", "czech koruna": "CZK", "kč": "CZK",
  "swedish krona": "SEK", "swedish kronor": "SEK", kronor: "SEK",
  "norwegian krone": "NOK", "norwegian kroner": "NOK",
  "danish krone": "DKK", "danish kroner": "DKK",
  "₺": "TRY", lira: "TRY", "turkish lira": "TRY",
  real: "BRL", reais: "BRL", "r$": "BRL",
  rand: "ZAR", "mexican peso": "MXN", "mexican pesos": "MXN", peso: "MXN", pesos: "MXN",
  baht: "THB", "฿": "THB", shekel: "ILS", shekels: "ILS", "₪": "ILS",
  ringgit: "MYR", rupiah: "IDR", "philippine peso": "PHP", "₱": "PHP",
  leu: "RON", lei: "RON", "icelandic krona": "ISK",
};

const SYMBOLS = /^(us\$|c\$|a\$|nz\$|hk\$|r\$|[$€£¥₹₩₺฿₪₱])/;

const _resolve = (raw) => {
  const s = (raw || "").trim().toLowerCase().replace(/\s+/g, " ");
  if (!s) return null;
  if (ALIASES[s]) return ALIASES[s];
  const up = s.toUpperCase();
  return CODES.has(up) ? up : null;
};

// "1,000.50", "1.000,50", "12,5", "1 000" -> number. A lone separator followed by
// exactly three digits is a thousands separator; anything else is a decimal mark.
const _parseAmount = (raw) => {
  let s = raw.replace(/[\s_']/g, "");
  const lastComma = s.lastIndexOf(",");
  const lastDot = s.lastIndexOf(".");
  if (lastComma >= 0 && lastDot >= 0) {
    const dec = lastComma > lastDot ? "," : ".";
    const thou = dec === "," ? "." : ",";
    s = s.split(thou).join("").replace(dec, ".");
  } else if (lastComma >= 0 || lastDot >= 0) {
    const sep = lastComma >= 0 ? "," : ".";
    const parts = s.split(sep);
    const thousands =
      parts.length > 2 || (parts[1].length === 3 && parts[0].length <= 3 && parts[0] !== "0");
    s = thousands ? parts.join("") : parts.join(".");
  }
  const n = Number(s);
  return Number.isFinite(n) && n >= 0 ? n : null;
};

// "<amount> <src>", "<src><amount>", "<src>" — returns { amount, src } or null.
const _parseSide = (raw) => {
  let s = raw.trim();
  let src = null;
  const sym = s.match(SYMBOLS);
  if (sym) {
    src = _resolve(sym[1]);
    s = s.slice(sym[1].length).trim();
  }
  const m = s.match(/^(\d[\d\s.,_']*)?\s*(.*)$/);
  if (!m) return null;
  const amountRaw = (m[1] || "").trim();
  let rest = m[2].trim();
  if (!src && rest) {
    src = _resolve(rest);
    rest = "";
  } else if (src && rest) {
    // "$10 usd" is fine, "$10 cats" is not.
    if (_resolve(rest) !== src) return null;
  }
  if (!src) return null;
  const amount = amountRaw ? _parseAmount(amountRaw) : 1;
  if (amount === null) return null;
  return { amount, src, hasAmount: !!amountRaw };
};

const _parse = (query) => {
  let q = query.trim().toLowerCase();
  if (!q || q.length > MAX_QUERY_LEN) return null;
  q = q
    .replace(/[?!]+$/, "")
    .replace(/^(convert|how much is|what is|what's)\s+/, "")
    .replace(/\s+(worth|in total)$/, "")
    .trim();

  const parts = q.split(/\s+(?:to|in|into|as)\s+|\s*(?:=|->|→)\s*/);
  if (parts.length > 2) return null;

  let left = parts[0];
  let dst = null;
  if (parts.length === 2) {
    dst = _resolve(parts[1]);
    if (!dst) return null;
  } else {
    // "10 usd eur": last word is the target when the rest still parses.
    const words = left.split(/\s+/);
    if (words.length >= 2) {
      const last = _resolve(words[words.length - 1]);
      const head = _parseSide(words.slice(0, -1).join(" "));
      if (last && head) {
        left = words.slice(0, -1).join(" ");
        dst = last;
      }
    }
  }

  const side = _parseSide(left);
  if (!side) return null;
  // A bare currency word ("euro") is a search, not a conversion.
  if (!dst && !side.hasAmount) return null;
  if (!dst) dst = side.src === defaultTarget ? (defaultTarget === "USD" ? "EUR" : "USD") : defaultTarget;
  if (dst === side.src) return null;
  return { amount: side.amount, src: side.src, dst };
};

const _cache = new Map();

const _rates = async (base, fetchFn) => {
  const hit = _cache.get(base);
  if (hit && Date.now() - hit.at < CACHE_MS) return hit.data;
  const res = await fetchFn(`${API}?base=${encodeURIComponent(base)}`);
  if (!res.ok) throw new Error(`frankfurter ${res.status}`);
  const data = await res.json();
  _cache.set(base, { at: Date.now(), data });
  return data;
};

const _esc = (s) =>
  String(s)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

let _names;
const _name = (code, amount) => {
  try {
    _names ??= new Intl.DisplayNames(["en"], { type: "currency" });
    const n = _names.of(code);
    if (n && n !== code) return amount === 1 ? n : n.replace(/(Dollar|Euro|Pound|Franc|Rupee|Peso)$/, "$1s");
  } catch {}
  return code;
};

const _fmt = (n) => {
  const abs = Math.abs(n);
  const digits = abs === 0 || abs >= 1 ? 2 : Math.min(8, 2 - Math.floor(Math.log10(abs)) + 1);
  return new Intl.NumberFormat("en-US", {
    minimumFractionDigits: abs >= 1 && !Number.isInteger(n) ? 2 : 0,
    maximumFractionDigits: digits,
  }).format(n);
};

const _date = (iso) => {
  try {
    return new Intl.DateTimeFormat("en-GB", { day: "numeric", month: "short", year: "numeric", timeZone: "UTC" }).format(
      new Date(`${iso}T00:00:00Z`),
    );
  } catch {
    return iso;
  }
};

export const slot = {
  isClientExposed: false,
  id: "currency-slot",
  name: "Currency",
  description: 'Converts currencies in the search bar ("10 usd to eur") with ECB reference rates.',
  position: "at-a-glance",

  settingsSchema: [
    { key: "enabled", label: "Enabled", type: "toggle" },
    {
      key: "defaultTarget",
      label: "Default target currency",
      description: 'Used when the query names no target, e.g. "10 usd".',
      type: "text",
      placeholder: "EUR",
    },
  ],

  configure(settings) {
    enabled = settings?.enabled !== "false" && settings?.enabled !== false;
    const t = String(settings?.defaultTarget || "").trim().toUpperCase();
    defaultTarget = CODES.has(t) ? t : "EUR";
  },

  trigger(query) {
    return enabled && _parse(query) !== null;
  },

  async execute(query, context) {
    const p = _parse(query);
    if (!p) return { html: "" };
    const fetchFn = context?.fetch || fetch;
    try {
      const data = await _rates(p.src, fetchFn);
      const rate = data?.rates?.[p.dst];
      if (typeof rate !== "number") return { html: "" };
      const result = p.amount * rate;
      return {
        html: `<div class="currency-widget">
  <div class="currency-from">${_esc(_fmt(p.amount))} ${_esc(_name(p.src, p.amount))} equals</div>
  <div class="currency-result">${_esc(_fmt(result))} <span class="currency-unit">${_esc(_name(p.dst, result))}</span></div>
  <div class="currency-rates">1 ${p.src} = ${_esc(_fmt(rate))} ${p.dst} · 1 ${p.dst} = ${_esc(_fmt(1 / rate))} ${p.src}</div>
  <div class="currency-source">ECB reference rate · ${_esc(_date(data.date))}</div>
</div>`,
      };
    } catch (err) {
      console.error("[currency-slot] rate lookup failed", err);
      return { html: "" };
    }
  },
};

// Exported for the local test script only; Degoog ignores unknown exports.
export const _test = { _parse, _parseAmount, _fmt, _name };

export default { slot };
