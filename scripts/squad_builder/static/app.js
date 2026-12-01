const XI_MAX = 11;
const BENCH_MAX = 4;
const BUDGET = 100.0;

let players = {};      // player_id -> pool row
let squads = [];       // squad summaries
let currentSquadId = null;
let currentSquadIsActive = false;
let activeChip = null; // null | "wildcard" | "free_hit" | "bench_boost" | "triple_captain"
// player_id -> what it cost when added to the squad currently on the pitch (£m) - the budget
// check sums THIS, not today's live price, so a price rise on a player you already hold
// doesn't read as "over budget" (real FPL: your bank only moves on actual transfers). Reset
// whenever a squad is (re)rendered (renderSquadOnPitch), from that squad's own purchase_price
// (falls back to live price for squads with no purchase_price of their own, e.g. the
// optimizer/real-squad read-only previews); a freshly click-added player is stamped with
// today's live price in addPlayerToSquad, same as a real buy would cost.
let purchasePrices = {};
// The real-money anchor for "Remaining": your actual FPL bank, and the sell price of every
// player you really own (GET /api/budget-basis - see that endpoint's docstring). Null until
// loaded, and stays null when there's no real squad yet (pre-GW1), in which case updateSummary
// falls back to the £100m-minus-cost-basis sum below.
let budgetBasis = null;
const FILTER_DEFAULTS = {
  pos: "ALL", search: "", sortKey: "projected_points", sortDir: "desc",
  minPrice: null, maxPrice: null, minOwnership: null, maxOwnership: null, teams: [],
};
let poolFilter = { ...FILTER_DEFAULTS, teams: [] };

const pitch = document.getElementById("pitch");
const xiRowsByPos = {
  FWD: document.getElementById("fwdRow"),
  MID: document.getElementById("midRow"),
  DEF: document.getElementById("defRow"),
  GKP: document.getElementById("gkpRow"),
};
const XI_ROW_MAX = { GKP: 1, DEF: 5, MID: 5, FWD: 3 }; // mirrors optimize_squad.py's XI_POSITION_MAX
const XI_ROW_MIN = { GKP: 1, DEF: 3, MID: 2, FWD: 1 }; // mirrors optimize_squad.py's XI_POSITION_MIN
function xiRows() {
  return Object.values(xiRowsByPos);
}
function xiTotalCount() {
  return xiRows().reduce((n, el) => n + el.children.length, 0);
}
const benchGk = document.getElementById("benchGk");
const benchSubs = document.getElementById("benchSubs");
function benchTotalCount() {
  return benchGk.children.length + benchSubs.children.length;
}
const poolList = document.getElementById("poolList");
const template = document.getElementById("cardTemplate");

async function api(path, options) {
  const res = await fetch(path, {
    ...options,
    headers: { "Content-Type": "application/json", ...(options && options.headers) },
  });
  if (!res.ok) {
    const body = await res.json().catch(() => ({}));
    throw new Error(body.detail ? JSON.stringify(body.detail) : `${res.status} ${res.statusText}`);
  }
  return res.status === 204 ? null : res.json();
}

// status: 'a' = available (no badge). Anything else (i/d/s/n - Injured/Doubtful/Suspended/Not available)
// gets a badge. next_round preferred over this_round (fixed 2026-08-28, caught live - same
// bug as rpt__player_projected_points.play_probability, see that model's own comment for the
// full story): this_round isn't reliably null when it's stale - confirmed live, Matheus
// Nunes had chance_of_playing_this_round = 100 (a leftover from FPL's own "current event"
// pointer still sitting on the just-finished gameweek) while chance_of_playing_next_round
// correctly showed 75 with real injury news attached. next_round describes the upcoming
// gameweek this card's own numbers are already about (next_gw_points etc.), so it's the
// right one to prefer here regardless of whether this_round happens to be populated.
// "DOUBT" not "DBT" - deliberately not the same abbreviation as this project's own "dbt"
// tool, which shows up constantly elsewhere in this UI's own data (model names etc).
const FITNESS_LABEL = { i: "INJ", d: "DOUBT", s: "SUS", n: "N/A" };
function fitnessBadge(p) {
  if (!p.status || p.status === "a") return "";
  const label = FITNESS_LABEL[p.status] || (p.status_label || "?").slice(0, 3).toUpperCase();
  const chance = p.chance_of_playing_next_round ?? p.chance_of_playing_this_round;
  return chance === null || chance === undefined ? label : `${label} ${chance}%`;
}

// Price-change signal (added 2026-08-28) - from rpt__price_change_watch (transfer/
// ownership momentum, not the price itself), which only has a row for a player with real
// signal - most players show nothing here. Icon shape encodes certainty, not just color: a
// SOLID filled triangle for an already-happened move (cost_change_event, a fact) vs an OPEN
// chevron outline for a mere candidate (predicted, hasn't moved yet) - "_candidate" and a
// bare "rise"/"fall" mean genuinely different things and shouldn't look identical. SVG, not
// a Unicode ▲/▼ glyph - this project already hit inconsistent/near-invisible Unicode arrow
// rendering once before (see the swap-btn icon's own comment) and switched to SVG paths for
// exactly that reason.
const PRICE_WATCH_ICON = {
  rise: '<svg viewBox="0 0 24 24" width="13" height="13" fill="currentColor"><path d="M12 5 L20 17 L4 17 Z"/></svg>',
  fall: '<svg viewBox="0 0 24 24" width="13" height="13" fill="currentColor"><path d="M12 19 L4 7 L20 7 Z"/></svg>',
  rising_candidate: '<svg viewBox="0 0 24 24" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M5 15 L12 8 L19 15"/></svg>',
  falling_candidate: '<svg viewBox="0 0 24 24" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M5 9 L12 16 L19 9"/></svg>',
};
const PRICE_WATCH = {
  rising_candidate: { dir: "up", confirmed: false, label: "Price may rise soon - rising transfer/ownership momentum" },
  rise: { dir: "up", confirmed: true, label: "Price already rose this event" },
  falling_candidate: { dir: "down", confirmed: false, label: "Price may fall soon - falling transfer/ownership momentum" },
  fall: { dir: "down", confirmed: true, label: "Price already fell this event" },
};
function priceWatchBadge(p) {
  const w = PRICE_WATCH[p.price_watch_status];
  if (!w) return null;
  const el = document.createElement("span");
  el.className = `price-watch price-watch-${w.dir} ${w.confirmed ? "price-watch-confirmed" : "price-watch-candidate"}`;
  el.innerHTML = PRICE_WATCH_ICON[p.price_watch_status];
  el.title = w.label;
  return el;
}

// Per-gameweek breakdown for the next 3 gameweeks (max) - "next" is relative to whatever
// gameweek is actually current server-side (next_gw/next_gw_plus_1/next_gw_plus_2 on
// rpt__player_projected_points), so this slides forward on its own as gameweeks pass; no
// date math needed here. Uses whichever of the 3 pairs the API actually returned (skips any
// with a null gameweek number - happens near a season's end when there's no "next+2" left).
const GW_FIELDS = [
  ["next_gw_number", "next_gw_points"],
  ["next_gw_plus_1_number", "next_gw_plus_1_points"],
  ["next_gw_plus_2_number", "next_gw_plus_2_points"],
];
// Each gameweek gets its own color (gw-slot-0/1/2, cycling if there were ever more than 3)
// so GW1/GW2/GW3 read as distinct at a glance instead of a wall of same-colored numbers.
// All values here are numeric (gameweek numbers, points) - safe to build as HTML directly.
function gwBreakdownHtml(p) {
  const chips = GW_FIELDS
    .filter(([numKey]) => p[numKey] !== undefined && p[numKey] !== null)
    .map(([numKey, ptsKey], i) =>
      `<span class="gw-chip gw-slot-${i}">GW${p[numKey]} <b>${Number(p[ptsKey]).toFixed(1)}</b></span>`
    );
  if (p.projected_points !== undefined) {
    chips.push(`<span class="gw-chip gw-total">Total <b>${Number(p.projected_points).toFixed(1)}</b></span>`);
  }
  return chips.join("");
}

function buildCard(p, zone) {
  const node = template.content.firstElementChild.cloneNode(true);
  node.dataset.playerId = p.player_id;
  node.classList.add(`pos-${p.position_short}`);
  node.querySelector(".card-name").textContent = p.web_name;
  const badge = fitnessBadge(p);
  if (badge) {
    const badgeEl = document.createElement("span");
    badgeEl.className = `fit-badge fit-${p.status}`;
    badgeEl.title = p.news || p.status_label || "";
    badgeEl.textContent = badge;
    node.querySelector(".card-name").after(badgeEl);
  }
  // Projected points shown on the .card-gws line below (per-GW breakdown + Total), not
  // repeated here.
  // Split into a truncating part (position + team - team names like "Sunderland" or
  // "Nott'm Forest" are long and vary a lot) and a fixed part that never truncates -
  // previously this was all one string, so a long team name could push the price itself
  // off the edge and clip it to a bare "£5...." with no digits left showing.
  const ownershipPart = p.ownership !== undefined ? ` · ${Number(p.ownership).toFixed(1)}% owned` : "";
  const metaEl = node.querySelector(".card-meta");
  metaEl.innerHTML = "";
  const teamEl = document.createElement("span");
  teamEl.className = "card-meta-team";
  teamEl.textContent = `${p.position_short} · ${p.team_name}`;
  const priceEl = document.createElement("span");
  priceEl.className = "card-meta-price";
  priceEl.textContent = `£${Number(p.price).toFixed(1)}m${ownershipPart}`;
  const watchBadge = priceWatchBadge(p);
  if (watchBadge) priceEl.append(watchBadge);
  metaEl.append(teamEl, priceEl);
  metaEl.title = `${teamEl.textContent} · ${priceEl.textContent}`;
  const gwEl = node.querySelector(".card-gws");
  gwEl.innerHTML = gwBreakdownHtml(p);
  gwEl.title = gwEl.textContent;
  if (p.is_captain) node.querySelector('[data-role="captain"]').classList.add("active");
  if (p.is_vice_captain) node.querySelector('[data-role="vice"]').classList.add("active");
  const paidBtn = node.querySelector('[data-role="paid"]');
  if (paidBtn) {
    const paid = purchasePrices[p.player_id];
    paidBtn.title = paid !== undefined
      ? `Paid £${Number(paid).toFixed(1)}m - click to edit`
      : "Set what you paid for this player";
  }
  return node;
}

function placedPlayerIds() {
  const ids = new Set();
  document.querySelectorAll(".pitch-row .card, .bench-slot .card").forEach((c) => ids.add(Number(c.dataset.playerId)));
  return ids;
}

// Strips accents/diacritics (é -> e) via Unicode decomposition, then transliterates the
// handful of Nordic/other letters that aren't combining marks and so survive NFD unchanged
// (ø, æ, å, ...) - covers "Odegaard" matching "Ødegaard" without needing the special
// character on a standard keyboard.
const EXTRA_LETTER_MAP = { ø: "o", æ: "ae", å: "a", đ: "d", ł: "l", ß: "ss" };
function normalizeText(s) {
  return s
    .normalize("NFD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[øæåđłß]/g, (ch) => EXTRA_LETTER_MAP[ch]);
}

function renderPool() {
  const placed = placedPlayerIds();
  const q = normalizeText(poolFilter.search.trim());
  const { sortKey, sortDir, minPrice, maxPrice, minOwnership, maxOwnership, teams } = poolFilter;
  const dir = sortDir === "asc" ? 1 : -1;

  const rows = Object.values(players)
    .filter((p) => poolFilter.pos === "ALL" || p.position_short === poolFilter.pos)
    .filter((p) => !q || normalizeText(p.web_name).includes(q))
    .filter((p) => !teams.length || teams.includes(p.team_id))
    .filter((p) => minPrice == null || Number(p.price) >= minPrice)
    .filter((p) => maxPrice == null || Number(p.price) <= maxPrice)
    .filter((p) => minOwnership == null || Number(p.ownership) >= minOwnership)
    .filter((p) => maxOwnership == null || Number(p.ownership) <= maxOwnership)
    .sort((a, b) => {
      const av = a[sortKey], bv = b[sortKey];
      if (typeof av === "string") return dir * av.localeCompare(bv);
      return dir * (av - bv);
    });

  poolList.innerHTML = "";
  for (const p of rows) {
    const card = buildCard(p, "pool");
    // Pool now always shows every player matching the current filters, not just ones you
    // haven't picked yet - previously an already-placed player just vanished from the pool
    // entirely, which meant the only way to browse/search the full player list was to keep
    // an empty "scratch" squad active. Already-placed players stay visible, just dimmed
    // with a tick instead of the add button (see .already-selected in style.css) - added
    // and swap-btn/add-btn's own zone/state-gated display pattern, extended the same way.
    if (placed.has(p.player_id)) card.classList.add("already-selected");
    poolList.appendChild(card);
  }
}

// Real-squad diff context (added 2026-08-24, prompted by "made two transfers but nothing
// shows I will take a hit" - the -4 hit info previously only lived in the Compare modal,
// which you had to explicitly open and opt in the real squad to see; a transfer count that
// only shows up if you go looking for it isn't actually "shown"). Fetched once at load and
// cached client-side, not re-fetched on every keystroke - your real squad and free-transfer
// count don't change while you're editing a draft.
let realSquadPlayerIds = null; // null = not loaded yet/unavailable (pre-GW1, FPL_TEAM_ID unset)
let freeTransfersAvailable = null;

async function loadRealDiffContext() {
  try {
    const [real, ft] = await Promise.all([api("/api/real-squad"), api("/api/free-transfers")]);
    realSquadPlayerIds = new Set(real.players.map((p) => p.player_id));
    freeTransfersAvailable = ft.free_transfers_available;
  } catch (e) {
    realSquadPlayerIds = null;
    freeTransfersAvailable = null;
  }
}

// Wildcard and Free Hit both mean unlimited free transfers for the gameweek - no hit
// regardless of how many players differ from your real squad (real FPL rule, added
// 2026-08-24: no hits with Free Hit or Wildcard).
// Free Hit specifically also reverts your squad back to what it was after the gameweek ends
// - this planner has no notion of "next gameweek's squad" separate from "this one" (see
// activeChip's own comment in index.html: chips here are a planning label, not a real
// chip-usage tracker), so that reversion isn't and can't be modeled here; the hit-cost
// exemption is the only rule this planner can actually apply.
function hasUnlimitedTransfersChip() {
  return activeChip === "wildcard" || activeChip === "free_hit";
}

function updateRealDiffSummary() {
  const el = document.getElementById("realDiffSummary");
  if (!realSquadPlayerIds) {
    el.hidden = true;
    return;
  }
  const placed = placedPlayerIds();
  const transfersOut = [...realSquadPlayerIds].filter((id) => !placed.has(id)).length;
  const chipActive = hasUnlimitedTransfersChip();
  const hitCost = chipActive ? 0 : Math.max(0, transfersOut - freeTransfersAvailable) * 4;
  el.hidden = false;
  el.classList.toggle("has-hit", hitCost > 0);
  if (transfersOut === 0) {
    el.textContent = "Matches your real squad";
  } else if (chipActive) {
    const chipLabel = activeChip === "wildcard" ? "Wildcard" : "Free Hit";
    el.textContent = `${transfersOut} transfer${transfersOut === 1 ? "" : "s"} vs real squad — free (${chipLabel} active)`
      + (activeChip === "free_hit" ? ", squad reverts after this GW" : "");
  } else {
    el.textContent = `${transfersOut} transfer${transfersOut === 1 ? "" : "s"} vs real squad (${freeTransfersAvailable} free)`
      + (hitCost > 0 ? ` — takes a -${hitCost} hit` : "");
  }
}

function updateSummary() {
  const placedIds = [...placedPlayerIds()];
  const placed = placedIds.map((id) => players[id]).filter(Boolean);
  // Squad value: today's live price - informational, what this exact squad would cost to buy
  // right now. Budget used: cost basis (purchasePrices), what was actually paid - this is what
  // the £100m cap is checked against, so a price rise on a player you already hold shows up as
  // extra squad value, not as an "over budget" error.
  const totalPrice = placed.reduce((sum, p) => sum + Number(p.price), 0);
  const budgetUsed = placedIds.reduce(
    (sum, id) => sum + (purchasePrices[id] !== undefined ? purchasePrices[id] : Number(players[id]?.price ?? 0)),
    0
  );
  // Real anchor when we have one: your actual bank, plus what you'd get for the players you
  // own but have dropped from this draft, minus today's price of everyone in the draft you
  // don't own yet. Same sum FPL does, and the right one for a wildcard (nothing is kept, so
  // it becomes bank + sell value of the whole squad - cost of the new one). Falls back to
  // £100m minus cost basis when there's no real squad to anchor to.
  let remaining;
  let remainingTitle;
  if (budgetBasis && budgetBasis.bank !== null && budgetBasis.owned) {
    const sellPriceById = new Map(
      budgetBasis.owned.map((o) => [String(o.player_id), Number(o.sell_price)])
    );
    const placedSet = new Set(placedIds.map(String));
    let soldValue = 0;
    sellPriceById.forEach((sellPrice, id) => {
      if (!placedSet.has(id)) soldValue += sellPrice;
    });
    const boughtCost = placedIds
      .filter((id) => !sellPriceById.has(String(id)))
      .reduce((sum, id) => sum + Number(players[id]?.price ?? 0), 0);
    remaining = Number(budgetBasis.bank) + soldValue - boughtCost;
    remainingTitle =
      "Your real FPL bank, plus the sell price of players you've dropped, minus today's price of players you've added.";
  } else {
    remaining = BUDGET - budgetUsed;
    remainingTitle = "Based on what you paid for each player, not today's live price.";
  }
  document.getElementById("squadValue").textContent = `£${totalPrice.toFixed(1)}m`;
  document.getElementById("budgetTotal").textContent = `£${BUDGET.toFixed(1)}m`;
  const remainingEl = document.getElementById("budgetRemaining");
  remainingEl.textContent = `£${remaining.toFixed(1)}m`;
  remainingEl.title = remainingTitle;
  remainingEl.classList.toggle("over-budget", remaining < 0);

  const counts = { GKP: 0, DEF: 0, MID: 0, FWD: 0 };
  placed.forEach((p) => counts[p.position_short]++);
  document.getElementById("posSummary").textContent =
    `GKP ${counts.GKP}/2 · DEF ${counts.DEF}/5 · MID ${counts.MID}/5 · FWD ${counts.FWD}/3`;

  const xiCount = xiTotalCount();
  const benchCount = benchTotalCount();
  document.getElementById("xiCount").textContent = `(${xiCount}/${XI_MAX})`;
  document.getElementById("benchCount").textContent = `(${benchCount}/${BENCH_MAX})`;
  document.getElementById("xiSummary").textContent = `Squad ${xiCount + benchCount}/15`;

  // Formation from the pitch's own row counts (GKP always implied 1) - e.g. "4-4-2".
  const formationEl = document.getElementById("formation");
  const xiCounts = { DEF: xiRowsByPos.DEF.children.length, MID: xiRowsByPos.MID.children.length, FWD: xiRowsByPos.FWD.children.length };
  formationEl.textContent = xiCount > 0 ? `${xiCounts.DEF}-${xiCounts.MID}-${xiCounts.FWD}` : "";

  updateProjectionSummary();
  updateRealDiffSummary();
  updateCaptainSuggestions();
}

// Top 3 starting-XI players by next gameweek's projected points - captaincy is a per-gameweek
// call (2x, or 3x under Triple Captain), so this ranks on next_gw_points specifically, not the
// multi-GW total updateProjectionSummary uses. Bench players are excluded - a benched captain
// hands the armband to the vice (this planner doesn't model that handoff), so only starters are
// realistic captain choices. Each suggestion is clickable and sets that player as captain
// directly, same as clicking their card's own "C" button.
function updateCaptainSuggestions() {
  const el = document.getElementById("captainSuggestions");
  const cards = [...document.querySelectorAll(".pitch-row .card")];
  const currentCaptainId = (() => {
    const active = document.querySelector('.pitch-row .cap-btn[data-role="captain"].active');
    return active ? Number(active.closest(".card").dataset.playerId) : null;
  })();
  const ranked = cards
    .map((c) => players[Number(c.dataset.playerId)])
    .filter((p) => p && p.next_gw_points !== undefined && p.next_gw_points !== null)
    .sort((a, b) => Number(b.next_gw_points) - Number(a.next_gw_points))
    .slice(0, 3);
  if (!ranked.length) {
    el.innerHTML = "";
    return;
  }
  el.innerHTML = ranked
    .map((p, i) => {
      const isCaptain = p.player_id === currentCaptainId;
      return `<button type="button" class="gw-chip captain-suggestion${isCaptain ? " is-captain" : ""}" data-player-id="${p.player_id}" title="Set ${p.web_name} as captain">`
        + `<span class="rank">${i + 1}.</span>${p.web_name} <b>${Number(p.next_gw_points).toFixed(1)}</b>${isCaptain ? " (C)" : ""}</button>`;
    })
    .join("");
}

document.getElementById("captainSuggestions").addEventListener("click", (evt) => {
  const btn = evt.target.closest(".captain-suggestion");
  if (!btn) return;
  const playerId = Number(btn.dataset.playerId);
  const card = [...document.querySelectorAll(".pitch-row .card")]
    .find((c) => Number(c.dataset.playerId) === playerId);
  const capBtn = card && card.querySelector('.cap-btn[data-role="captain"]');
  if (!capBtn) return;
  document
    .querySelectorAll('.cap-btn[data-role="captain"].active')
    .forEach((b) => b.classList.remove("active"));
  capBtn.classList.add("active");
  updateSummary();
  refreshValidation();
});

// Squad-level projected points, per gameweek plus a combined total - Starting XI only
// (bench doesn't score unless subbed in), captain's points doubled for every gameweek shown
// (the real FPL rule; this tool doesn't model auto-subs or a captain who later gets
// transferred out, so treat this as a planning estimate, not a guarantee).
function updateProjectionSummary() {
  // Bench Boost: bench scores too, not just the XI. Triple Captain: captain scores 3x, not
  // 2x. Both only change this client-side summary - not the real effective-points pipeline
  // (compute_my_squad_effective_points.py / substitution.py), which is a separate, already
  // scheduled system this planner toggle deliberately doesn't touch.
  const cards = activeChip === "bench_boost"
    ? [...document.querySelectorAll(".pitch-row .card, .bench-slot .card")]
    : [...document.querySelectorAll(".pitch-row .card")];
  const captainMultiplier = activeChip === "triple_captain" ? 3 : 2;
  const gwSums = GW_FIELDS.map(() => 0);
  const gwNumbers = GW_FIELDS.map(() => null);
  const hasGw = GW_FIELDS.map(() => false);
  cards.forEach((c) => {
    const p = players[Number(c.dataset.playerId)];
    if (!p) return;
    const capBtn = c.querySelector('[data-role="captain"]');
    const isCaptain = capBtn && capBtn.classList.contains("active");
    GW_FIELDS.forEach(([numKey, ptsKey], i) => {
      if (p[numKey] !== undefined && p[numKey] !== null) {
        hasGw[i] = true;
        gwNumbers[i] = p[numKey];
        gwSums[i] += Number(p[ptsKey]) * (isCaptain ? captainMultiplier : 1);
      }
    });
  });
  const chips = GW_FIELDS
    .map((_, i) => (hasGw[i] ? `<span class="gw-chip gw-slot-${i}">GW${gwNumbers[i]} <b>${gwSums[i].toFixed(1)}</b></span>` : ""))
    .filter(Boolean);
  if (cards.length) {
    const total = gwSums.reduce((a, b) => a + b, 0);
    chips.push(`<span class="gw-chip gw-total">Total <b>${total.toFixed(1)}</b></span>`);
  }
  document.getElementById("projSummary").innerHTML = chips.join("");
}

// purchase_price sent explicitly per player, from the client-side purchasePrices map (set on
// squad load, on add, and by the manual "paid" edit) - the authoritative source for what was
// paid, so a manual edit round-trips through save instead of being silently overwritten by
// the server's own carry-forward logic.
function purchasePriceFor(playerId) {
  return purchasePrices[playerId] !== undefined ? Number(purchasePrices[playerId]) : null;
}

function collectPayload() {
  const players_out = [];
  document.querySelectorAll(".pitch-row .card").forEach((c) => {
    const playerId = Number(c.dataset.playerId);
    players_out.push({
      player_id: playerId,
      is_starting: true,
      is_captain: c.querySelector('[data-role="captain"]').classList.contains("active"),
      is_vice_captain: c.querySelector('[data-role="vice"]').classList.contains("active"),
      bench_order: null,
      purchase_price: purchasePriceFor(playerId),
    });
  });
  // Bench GK sub has no bench_order (can only replace the starting GKP, not part of the
  // outfield 1/2/3 substitution priority) - matches real FPL.
  benchGk.querySelectorAll(".card").forEach((c) => {
    const playerId = Number(c.dataset.playerId);
    players_out.push({
      player_id: playerId,
      is_starting: false,
      is_captain: false,
      is_vice_captain: false,
      bench_order: null,
      purchase_price: purchasePriceFor(playerId),
    });
  });
  benchSubs.querySelectorAll(".card").forEach((c, idx) => {
    const playerId = Number(c.dataset.playerId);
    players_out.push({
      player_id: playerId,
      is_starting: false,
      is_captain: false,
      is_vice_captain: false,
      bench_order: idx + 1,
      purchase_price: purchasePriceFor(playerId),
    });
  });
  return players_out;
}

async function refreshValidation() {
  const payload = collectPayload();
  const errBox = document.getElementById("errors");
  if (payload.length === 0) {
    errBox.hidden = true;
    return;
  }
  try {
    const result = await api("/api/validate", {
      method: "POST",
      body: JSON.stringify({ players: payload, squad_id: viewingOptimizer ? null : currentSquadId }),
    });
    if (result.errors.length) {
      errBox.hidden = false;
      errBox.innerHTML = result.errors.map((e) => `<li>${e}</li>`).join("");
    } else {
      errBox.hidden = true;
    }
  } catch (e) {
    errBox.hidden = false;
    errBox.innerHTML = `<li>Validation check failed: ${e.message}</li>`;
  }
}

function onSquadChanged() {
  renderPool();
  updateSummary();
  refreshValidation();
}

// --- Sortable wiring ---
// forceFallback: true - uses Sortable's own JS-simulated drag instead of the native HTML5
// Drag and Drop API, which only responds to real OS-level drag gestures (not touch, and not
// synthetic mouse events from automated testing) and has inconsistent ghost-image behavior
// across browsers. The fallback works identically on mouse, touch, and automation.
new Sortable(poolList, {
  group: { name: "squad", pull: "clone", put: false },
  sort: false,
  animation: 150,
  forceFallback: true,
  // Same reason makeSlot()'s Sortables need this - without it, forceFallback's
  // mousedown-based drag detection swallows clicks on the i/+ buttons before they fire.
  // .already-selected is on the card root itself, not an inner control - Sortable's filter
  // matches the whole mousedown target chain, so it blocks dragging the card at all (a
  // player already on the pitch/bench doesn't need a second, duplicate copy of themselves
  // dragged in - makeSlot()'s capacity/position logic has no notion of "this is really the
  // same player twice").
  filter: ".info-btn, .add-btn, .swap-btn, .already-selected",
  preventOnFilter: false,
});

// One factory for every drop zone (pitch rows, both bench slots) - each just supplies its
// own capacity and an `allow` predicate deciding which cards it'll accept.
function makeSlot(el, { maxCount, allow, isXi }) {
  new Sortable(el, {
    group: { name: "squad", pull: true, put: true },
    animation: 150,
    forceFallback: true,
    // Without this, forceFallback's mousedown-based drag detection swallows clicks on the
    // C/V/✕ buttons before they ever fire - filter tells Sortable those elements aren't
    // drag handles, preventOnFilter:false lets their native click still go through.
    filter: ".cap-btn, .remove-btn, .info-btn, .add-btn, .swap-btn, .swap-target-btn",
    preventOnFilter: false,
    onMove(evt) {
      // Capacity is deliberately NOT checked here (only position eligibility) - a full
      // squad has every zone already at capacity, so blocking over-capacity drops outright
      // would make substituting a bench player into the XI (or vice versa) impossible. onAdd
      // below turns an over-capacity drop into a swap instead of rejecting it.
      return !allow || allow(evt.dragged);
    },
    onAdd(evt) {
      const dropped = evt.item;
      // Hard backstop, not just belt-and-braces: onMove's returned false isn't always
      // authoritative under fast/awkward drag gestures with forceFallback (confirmed
      // 2026-08-20 - a GKP card ended up in the FWD row live, past onMove's own position
      // check). If a drop that violates position slipped through anyway, undo it by putting
      // the card back where it came from, rather than leaving an invalid pitch.
      if (allow && !allow(dropped)) {
        evt.from.appendChild(dropped);
        onSquadChanged();
        return;
      }
      if (el.children.length > maxCount) {
        // Substitution: evict one existing occupant of this zone back to wherever the
        // dropped card came from, rather than just rejecting the drop. Whichever sibling
        // landed next to the dropped card (by drop index) is the one it visually displaced.
        const siblings = [...el.children].filter((c) => c !== dropped);
        const evicted = siblings[Math.min(evt.newIndex, siblings.length - 1)];
        if (evicted) evt.from.appendChild(evicted);
      } else if (isXi && xiTotalCount() > XI_MAX) {
        // Target row had room, but the overall XI was already at 11 via other rows - no
        // single unambiguous player to evict, so reject the drop rather than guess.
        evt.from.appendChild(dropped);
      }
      onSquadChanged();
    },
    onRemove() {
      onSquadChanged();
    },
    onSort() {
      onSquadChanged();
    },
  });
}
Object.entries(xiRowsByPos).forEach(([position, el]) =>
  makeSlot(el, { maxCount: XI_ROW_MAX[position], allow: (c) => c.classList.contains(`pos-${position}`), isXi: true })
);
// Bench GK sub can only ever be a GKP (matches real FPL: it can only replace the starting
// GKP); the 3 outfield subs can be anything else.
makeSlot(benchGk, { maxCount: 1, allow: (c) => c.classList.contains("pos-GKP") });
makeSlot(benchSubs, { maxCount: 3, allow: (c) => !c.classList.contains("pos-GKP") });

// Click-to-add alternative to drag-and-drop: drops a pool player into the first open slot
// for their position - a starting XI row if one has room (and the XI overall isn't already
// at 11), else the bench (GK sub for GKPs, one of the 3 outfield sub slots otherwise).
// Mirrors makeSlot()'s own capacity/position rules exactly, so a click-added player always
// lands somewhere a drag-and-drop of the same card would also have been allowed to land.
function addPlayerToSquad(playerId) {
  const p = players[playerId];
  if (!p) return;
  // Defensive - the pool's own add-btn is hidden for an already-selected player (see
  // renderPool/.already-selected), but this guards against a duplicate add regardless of
  // how it's triggered, since the squad can't hold the same player_id twice.
  if (placedPlayerIds().has(playerId)) return;
  purchasePrices[playerId] = Number(p.price);
  const card = buildCard(p, "xi");
  const row = xiRowsByPos[p.position_short];
  if (row.children.length < XI_ROW_MAX[p.position_short] && xiTotalCount() < XI_MAX) {
    row.appendChild(card);
    onSquadChanged();
    return;
  }
  if (p.position_short === "GKP") {
    if (benchGk.children.length < 1) {
      benchGk.appendChild(card);
      onSquadChanged();
      return;
    }
  } else if (benchSubs.children.length < 3) {
    benchSubs.appendChild(card);
    onSquadChanged();
    return;
  }
  alert(`No open ${p.position_short} slot - remove a player first.`);
}

// Click-based substitution: a guaranteed-reliable alternative to dragging a bench player
// onto an already-full XI row (which, in a complete 15-player squad, every row always is).
// Two clicks instead of one drag: swap-btn on a bench card arms it (highlighted, and every
// legal starting-XI target grows a "Sub in here" button), then clicking that button completes
// the swap - unambiguous since the user picks the exact starter to bench, rather than the
// tool having to guess one. Targets are real buttons, not bare-card clicks, because Sortable's
// forceFallback swallows mousedown/click on anything outside its own filter list.
//
// Not limited to same-position swaps: real FPL formations are flexible (e.g. 3-5-2 <-> 3-4-3),
// so a bench MID can sub in for a starting FWD as long as it's still a legal XI afterwards -
// the MID's own row must have spare room (it's *gaining* a player, not trading places within
// the same row) and the target's row can't drop below its position minimum. GKP never mixes
// with outfield positions (squad always carries exactly 2 GKP, XI always exactly 1).
let pendingSwapCard = null;
function clearPendingSwap() {
  if (pendingSwapCard) pendingSwapCard.classList.remove("pending-swap");
  pendingSwapCard = null;
  document.querySelectorAll(".card.swap-eligible").forEach((c) => c.classList.remove("swap-eligible"));
}
function startPendingSwap(card) {
  clearPendingSwap();
  card.classList.add("pending-swap");
  pendingSwapCard = card;
  const benchPosition = [...card.classList].find((c) => c.startsWith("pos-"))?.slice(4);
  const benchRow = xiRowsByPos[benchPosition];
  Object.entries(xiRowsByPos).forEach(([position, row]) => {
    const samePosition = position === benchPosition;
    const eligible =
      samePosition ||
      (benchPosition !== "GKP" &&
        position !== "GKP" &&
        benchRow.children.length < XI_ROW_MAX[benchPosition] &&
        row.children.length - 1 >= XI_ROW_MIN[position]);
    if (eligible) [...row.children].forEach((c) => c.classList.add("swap-eligible"));
  });
}
function completeSwap(targetCard) {
  const benchCard = pendingSwapCard;
  const benchZone = benchCard.parentElement;
  const benchPosition = [...benchCard.classList].find((c) => c.startsWith("pos-"))?.slice(4);
  xiRowsByPos[benchPosition].appendChild(benchCard);
  targetCard.remove();
  benchZone.appendChild(targetCard);
  clearPendingSwap();
  onSquadChanged();
}

// Captain/vice toggling, add-to-squad, the fixtures lookup, and click-based substitution
// all go through event delegation - clones from Sortable don't carry per-node listeners,
// so this must be delegated on the containers, not the cards.
function wireCardButtons(container) {
  container.addEventListener("click", (evt) => {
    const capBtn = evt.target.closest(".cap-btn");
    if (capBtn) {
      const role = capBtn.dataset.role; // "captain" | "vice"
      const alreadyActive = capBtn.classList.contains("active");
      document
        .querySelectorAll(`.cap-btn[data-role="${role}"].active`)
        .forEach((b) => b.classList.remove("active"));
      if (!alreadyActive) capBtn.classList.add("active");
      updateSummary();
      refreshValidation();
      return;
    }
    const paidBtn = evt.target.closest(".paid-btn");
    if (paidBtn) {
      const card = paidBtn.closest(".card");
      const playerId = Number(card.dataset.playerId);
      const p = players[playerId];
      const current = purchasePrices[playerId] !== undefined ? purchasePrices[playerId] : Number(p?.price ?? 0);
      const input = prompt(`What did you pay for ${p ? p.web_name : "this player"}? (£m)`, current.toFixed(1));
      if (input === null) return;
      const val = parseFloat(input);
      if (!Number.isFinite(val) || val <= 0) {
        alert("Enter a valid price in £m, e.g. 6.5");
        return;
      }
      purchasePrices[playerId] = val;
      paidBtn.title = `Paid £${val.toFixed(1)}m - click to edit`;
      updateSummary();
      refreshValidation();
      return;
    }
    const removeBtn = evt.target.closest(".remove-btn");
    if (removeBtn) {
      removeBtn.closest(".card").remove();
      clearPendingSwap();
      onSquadChanged();
      return;
    }
    const addBtn = evt.target.closest(".add-btn");
    if (addBtn) {
      addPlayerToSquad(Number(addBtn.closest(".card").dataset.playerId));
      return;
    }
    const swapBtn = evt.target.closest(".swap-btn");
    if (swapBtn) {
      const card = swapBtn.closest(".card");
      if (pendingSwapCard === card) clearPendingSwap();
      else startPendingSwap(card);
      return;
    }
    const infoBtn = evt.target.closest(".info-btn");
    if (infoBtn) {
      openFixturesModal(Number(infoBtn.closest(".card").dataset.playerId));
      return;
    }
    const swapTargetBtn = evt.target.closest(".swap-target-btn");
    if (swapTargetBtn && pendingSwapCard) {
      completeSwap(swapTargetBtn.closest(".card"));
    }
  });
}
wireCardButtons(pitch);
wireCardButtons(document.querySelector(".bench-row"));
wireCardButtons(poolList);

// --- Pool filter controls ---
document.getElementById("poolSearch").addEventListener("input", (evt) => {
  poolFilter.search = evt.target.value;
  renderPool();
});
document.getElementById("posTabs").addEventListener("click", (evt) => {
  const btn = evt.target.closest("button[data-pos]");
  if (!btn) return;
  document.querySelectorAll("#posTabs button").forEach((b) => b.classList.remove("active"));
  btn.classList.add("active");
  poolFilter.pos = btn.dataset.pos;
  renderPool();
});
document.getElementById("poolSort").addEventListener("change", (evt) => {
  const [sortKey, sortDir] = evt.target.value.split("-");
  poolFilter.sortKey = sortKey;
  poolFilter.sortDir = sortDir;
  renderPool();
});
// Each price/ownership bound has a number input and a range slider that mirror each
// other - either one can drive poolFilter, the other just follows so both stay in sync.
function wireRangeFilter(numberId, sliderId, field, fallback) {
  const numberEl = document.getElementById(numberId);
  const sliderEl = document.getElementById(sliderId);
  numberEl.addEventListener("input", () => {
    const v = numberEl.value;
    poolFilter[field] = v === "" ? null : Number(v);
    sliderEl.value = v === "" ? fallback : v;
    renderPool();
  });
  sliderEl.addEventListener("input", () => {
    numberEl.value = sliderEl.value;
    poolFilter[field] = Number(sliderEl.value);
    renderPool();
  });
}
wireRangeFilter("poolMinPrice", "poolMinPriceRange", "minPrice", 0);
wireRangeFilter("poolMaxPrice", "poolMaxPriceRange", "maxPrice", 15);
wireRangeFilter("poolMinOwnership", "poolMinOwnershipRange", "minOwnership", 0);
wireRangeFilter("poolMaxOwnership", "poolMaxOwnershipRange", "maxOwnership", 100);

document.getElementById("resetFiltersBtn").addEventListener("click", () => {
  poolFilter = { ...FILTER_DEFAULTS, teams: [] };
  document.getElementById("poolSearch").value = "";
  document.querySelectorAll("#posTabs button").forEach((b) => b.classList.toggle("active", b.dataset.pos === "ALL"));
  document.getElementById("poolSort").value = "projected_points-desc";
  document.getElementById("poolMinPrice").value = "";
  document.getElementById("poolMaxPrice").value = "";
  document.getElementById("poolMinOwnership").value = "";
  document.getElementById("poolMaxOwnership").value = "";
  document.getElementById("poolMinPriceRange").value = 0;
  document.getElementById("poolMaxPriceRange").value = 15;
  document.getElementById("poolMinOwnershipRange").value = 0;
  document.getElementById("poolMaxOwnershipRange").value = 100;
  document.querySelectorAll("#teamFilterPanel input[type=checkbox]").forEach((cb) => (cb.checked = false));
  updateTeamFilterBtnLabel();
  renderPool();
});

// --- Team filter (multi-select dropdown, built once the player pool is loaded) ---
function renderTeamFilterPanel() {
  const panel = document.getElementById("teamFilterPanel");
  const teamsById = new Map();
  Object.values(players).forEach((p) => teamsById.set(p.team_id, p.team_name));
  const sortedTeams = [...teamsById.entries()].sort((a, b) => a[1].localeCompare(b[1]));
  panel.innerHTML =
    `<div class="team-filter-actions">
      <button type="button" data-action="all">Select all</button>
      <button type="button" data-action="none">Clear</button>
    </div>` +
    sortedTeams
      .map(
        ([teamId, teamName]) =>
          `<label><input type="checkbox" value="${teamId}"> ${teamName}</label>`
      )
      .join("");
}
function updateTeamFilterBtnLabel() {
  const btn = document.getElementById("teamFilterBtn");
  const n = poolFilter.teams.length;
  if (n === 0) {
    btn.textContent = "All teams";
  } else if (n === 1) {
    const label = document.querySelector(`#teamFilterPanel input[value="${poolFilter.teams[0]}"]`)?.parentElement;
    btn.textContent = label ? label.textContent.trim() : "1 team";
  } else {
    btn.textContent = `${n} teams`;
  }
  btn.classList.toggle("active", n > 0);
}
// position:fixed panel, anchored to the button's current rect. Scroll/resize listeners
// alone aren't enough - a content reflow (the errors banner appearing, a card's height
// changing, anything above the button in the page shifting) moves the button without firing
// either event, and previously left the panel drifted away from it. A rAF loop re-reads the
// button's actual rect every frame instead, so the panel tracks it regardless of *why* it
// moved - the cost is trivial since this only runs while the panel is actually open.
let teamFilterPanelRaf = null;
function positionTeamFilterPanel() {
  const btn = document.getElementById("teamFilterBtn");
  const panel = document.getElementById("teamFilterPanel");
  const r = btn.getBoundingClientRect();
  panel.style.left = `${r.left}px`;
  panel.style.width = `${r.width}px`;
  panel.style.top = `${r.bottom + 4}px`;
}
function trackTeamFilterPanel() {
  const panel = document.getElementById("teamFilterPanel");
  if (panel.hidden) {
    teamFilterPanelRaf = null;
    return;
  }
  positionTeamFilterPanel();
  teamFilterPanelRaf = requestAnimationFrame(trackTeamFilterPanel);
}
document.getElementById("teamFilterBtn").addEventListener("click", (evt) => {
  evt.stopPropagation();
  const panel = document.getElementById("teamFilterPanel");
  panel.hidden = !panel.hidden;
  if (!panel.hidden && teamFilterPanelRaf === null) trackTeamFilterPanel();
});
// Belt and braces alongside the rAF loop above: browsers throttle rAF for backgrounded/
// inactive tabs, but scroll/resize listeners still fire immediately regardless, so this
// keeps the panel responsive even in that situation instead of waiting on a frame that may
// be deferred.
window.addEventListener(
  "scroll",
  () => {
    if (!document.getElementById("teamFilterPanel").hidden) positionTeamFilterPanel();
  },
  true
);
window.addEventListener("resize", () => {
  if (!document.getElementById("teamFilterPanel").hidden) positionTeamFilterPanel();
});
document.getElementById("teamFilterPanel").addEventListener("click", (evt) => {
  evt.stopPropagation();
  const actionBtn = evt.target.closest("button[data-action]");
  if (!actionBtn) return;
  const checkboxes = [...document.querySelectorAll("#teamFilterPanel input[type=checkbox]")];
  checkboxes.forEach((cb) => (cb.checked = actionBtn.dataset.action === "all"));
  poolFilter.teams = actionBtn.dataset.action === "all" ? checkboxes.map((cb) => Number(cb.value)) : [];
  updateTeamFilterBtnLabel();
  renderPool();
});
document.getElementById("teamFilterPanel").addEventListener("change", () => {
  poolFilter.teams = [...document.querySelectorAll("#teamFilterPanel input[type=checkbox]:checked")].map((cb) =>
    Number(cb.value)
  );
  updateTeamFilterBtnLabel();
  renderPool();
});
document.addEventListener("click", () => {
  document.getElementById("teamFilterPanel").hidden = true;
});

// --- Squad loading/switching ---
async function loadSquadList() {
  squads = await api("/api/squads");
  const select = document.getElementById("squadSelect");
  select.innerHTML = squads
    .map((s) => `<option value="${s.id}">${s.name}${s.is_active ? " ★" : ""}</option>`)
    .join("");
  if (currentSquadId && squads.some((s) => s.id === currentSquadId)) {
    select.value = currentSquadId;
  } else if (squads.length) {
    select.value = squads[0].id;
    currentSquadId = squads[0].id;
  }
}

// Shared by loadSquad() (a real draft squad) and viewOptimizerBtn's read-only preview (the
// optimizer's own pick, shaped identically by GET /api/optimizer-squad) - both just need
// their players placed onto the pitch/bench the same way.
function renderSquadOnPitch(squad) {
  xiRows().forEach((el) => (el.innerHTML = ""));
  benchGk.innerHTML = "";
  benchSubs.innerHTML = "";
  purchasePrices = {};
  squad.players.forEach((p) => {
    purchasePrices[p.player_id] = p.purchase_price !== undefined && p.purchase_price !== null
      ? Number(p.purchase_price)
      : Number(p.price);
  });
  const benchOutfield = squad.players
    .filter((p) => !p.is_starting && p.position_short !== "GKP")
    .sort((a, b) => (a.bench_order ?? 99) - (b.bench_order ?? 99));
  const benchKeeper = squad.players.find((p) => !p.is_starting && p.position_short === "GKP");
  squad.players
    .filter((p) => p.is_starting)
    .forEach((p) => xiRowsByPos[p.position_short].appendChild(buildCard(p, "xi")));
  if (benchKeeper) benchGk.appendChild(buildCard(benchKeeper, "bench"));
  benchOutfield.forEach((p) => benchSubs.appendChild(buildCard(p, "bench")));
}

async function loadSquad(id) {
  const squad = await api(`/api/squads/${id}`);
  currentSquadId = squad.id;
  currentSquadIsActive = squad.is_active;
  renderSquadOnPitch(squad);

  document.getElementById("activeBadge").hidden = !squad.is_active;
  document.getElementById("activateBtn").disabled = squad.is_active;
  activeChip = squad.active_chip;
  renderChipButtons();
  onSquadChanged();
}

document.getElementById("squadSelect").addEventListener("change", (evt) => {
  loadSquad(Number(evt.target.value));
});

// --- Optimizer pick preview (read-only) ---
let viewingOptimizer = false;
document.getElementById("viewOptimizerBtn").addEventListener("click", async () => {
  const btn = document.getElementById("viewOptimizerBtn");
  if (viewingOptimizer) {
    viewingOptimizer = false;
    document.body.classList.remove("viewing-optimizer");
    document.getElementById("optimizerBadge").hidden = true;
    btn.textContent = "View optimizer pick";
    btn.classList.remove("active");
    if (currentSquadId) await loadSquad(currentSquadId);
    return;
  }
  try {
    const squad = await api("/api/optimizer-squad");
    viewingOptimizer = true;
    document.body.classList.add("viewing-optimizer");
    document.getElementById("optimizerBadge").hidden = false;
    document.getElementById("activeBadge").hidden = true;
    btn.textContent = "Back to my squad";
    btn.classList.add("active");
    activeChip = null;
    renderChipButtons();
    renderSquadOnPitch(squad);
    onSquadChanged();
  } catch (e) {
    alert(`Couldn't load the optimizer's pick: ${e.message}`);
  }
});

// --- Recommended transfers (added 2026-08-24, next to View optimizer pick) - a modal offering
// the top 3, each applicable on its own or together, with any hits shown. ---
let bestTransferSuggestions = [];
let bestTransferFreeAvailable = 0;
let bestTransferSelected = new Set();

function renderBestTransferModal() {
  const list = document.getElementById("bestTransferList");
  list.innerHTML = bestTransferSuggestions.map((s, i) => {
    const priceNote = s.in_price > s.out_price ? ` (+£${(s.in_price - s.out_price).toFixed(1)}m)` : "";
    return `
      <label class="transfer-suggestion">
        <input type="checkbox" data-idx="${i}" ${bestTransferSelected.has(i) ? "checked" : ""}>
        <span class="transfer-suggestion-body">
          <span class="transfer-suggestion-swap"><span class="out">OUT ${s.out_web_name}</span> → <span class="in">IN ${s.in_web_name}</span></span>
          <span class="transfer-suggestion-detail">
            £${s.out_price.toFixed(1)}m, ${s.out_projected_points.toFixed(1)} pts → £${s.in_price.toFixed(1)}m, ${s.in_projected_points.toFixed(1)} pts${priceNote}
            — +${s.points_improvement.toFixed(1)} pts
          </span>
        </span>
      </label>`;
  }).join("");
  list.querySelectorAll("input[type=checkbox]").forEach((cb) => {
    cb.addEventListener("change", (evt) => {
      const idx = Number(evt.target.dataset.idx);
      if (evt.target.checked) bestTransferSelected.add(idx);
      else bestTransferSelected.delete(idx);
      renderBestTransferSummary();
    });
  });
  renderBestTransferSummary();
}

function renderBestTransferSummary() {
  const summary = document.getElementById("bestTransferSummary");
  const applyBtn = document.getElementById("bestTransferApplyBtn");
  const selected = [...bestTransferSelected].map((i) => bestTransferSuggestions[i]);
  const n = selected.length;
  const rawGain = selected.reduce((sum, s) => sum + s.points_improvement, 0);
  // Wildcard/Free Hit = unlimited free transfers this GW, regardless of how many are
  // selected here - see hasUnlimitedTransfersChip's own comment.
  const chipActive = hasUnlimitedTransfersChip();
  const hitCost = chipActive ? 0 : Math.max(0, n - bestTransferFreeAvailable) * 4;
  const net = rawGain - hitCost;
  applyBtn.disabled = n === 0;
  if (n === 0) {
    summary.innerHTML = `<span>${bestTransferFreeAvailable} free transfer${bestTransferFreeAvailable === 1 ? "" : "s"} available. Select at least one transfer above.</span>`;
    return;
  }
  const chipLabel = activeChip === "wildcard" ? "Wildcard" : "Free Hit";
  const hitLine = chipActive
    ? `<span>No hit — ${chipLabel} active (unlimited free transfers this GW)${activeChip === "free_hit" ? ", squad reverts after" : ""}</span>`
    : hitCost > 0
      ? `<span class="hit">Hit: -${hitCost} pts (${n - bestTransferFreeAvailable} paid transfer${n - bestTransferFreeAvailable === 1 ? "" : "s"})</span>`
      : `<span>No hit — covered by free transfers</span>`;
  summary.innerHTML = `
    <span>${n} transfer${n === 1 ? "" : "s"} selected, ${bestTransferFreeAvailable} free available</span>
    <span>Raw gain: +${rawGain.toFixed(1)} pts</span>
    ${hitLine}
    <span><b>Net: ${net >= 0 ? "+" : ""}${net.toFixed(1)} pts</b></span>
  `;
}

// Rearranges the 15 already on the pitch into the highest-scoring legal XI for the NEXT
// gameweek (POST /api/best-xi does the picking) - formation, captain, vice and bench order.
// Applied to the pitch only: saving stays a deliberate click, same as the transfer modal.
document.getElementById("autoPickBtn").addEventListener("click", async () => {
  const ids = [...placedPlayerIds()];
  if (ids.length !== 15) {
    alert(`Auto-pick needs all 15 players on the pitch - there are ${ids.length}.`);
    return;
  }
  let resp;
  try {
    resp = await api("/api/best-xi", {
      method: "POST",
      body: JSON.stringify({ players: ids, active_chip: activeChip }),
    });
  } catch (e) {
    alert(`Couldn't auto-pick the team: ${e.message}`);
    return;
  }
  const arrangementById = new Map(resp.players.map((p) => [p.player_id, p]));
  // purchase_price carried through explicitly: renderSquadOnPitch rebuilds the purchasePrices
  // map from what it's given, so omitting it would reset every player's cost basis to today's
  // live price and quietly move the budget.
  renderSquadOnPitch({
    players: ids.map((id) => ({
      ...players[id],
      ...arrangementById.get(Number(id)),
      purchase_price: purchasePrices[id] !== undefined ? purchasePrices[id] : players[id]?.price,
    })),
  });
  updateSummary();
  refreshValidation();
  const lines = [
    `Formation ${resp.formation} - ${resp.projected_points} projected points next gameweek`,
    `Captain ${resp.captain}, vice ${resp.vice_captain}`,
    resp.note,
    "Not saved yet - press Save to keep it.",
  ].filter(Boolean);
  alert(lines.join("\n"));
});

document.getElementById("bestTransferBtn").addEventListener("click", async () => {
  if (!currentSquadId) return;
  let resp;
  try {
    resp = await api(`/api/squads/${currentSquadId}/best-transfer`);
  } catch (e) {
    alert(`Couldn't get recommended transfers: ${e.message}`);
    return;
  }
  if (!resp.suggestions.length) {
    alert("No improving transfer found for this squad within budget.");
    return;
  }
  bestTransferSuggestions = resp.suggestions;
  bestTransferFreeAvailable = resp.free_transfers_available;
  bestTransferSelected = new Set([0]); // top suggestion pre-selected as a sensible default
  renderBestTransferModal();
  document.getElementById("bestTransferModal").hidden = false;
});

document.getElementById("bestTransferCloseBtn").addEventListener("click", () => {
  document.getElementById("bestTransferModal").hidden = true;
});
document.getElementById("bestTransferModal").addEventListener("click", (evt) => {
  if (evt.target.id === "bestTransferModal") evt.target.hidden = true;
});

// Applying edits the in-memory squad the same way any manual swap would (collectPayload +
// PUT) - doesn't bypass validation, so a combined-budget edge case this endpoint's simpler
// per-suggestion (not combined) budget check missed would still be caught before saving.
document.getElementById("bestTransferApplyBtn").addEventListener("click", async () => {
  const selected = [...bestTransferSelected].map((i) => bestTransferSuggestions[i]);
  if (!selected.length || !currentSquadId) return;
  const payload = collectPayload();
  for (const s of selected) {
    const idx = payload.findIndex((p) => p.player_id === s.out_player_id);
    if (idx === -1) {
      alert(`Couldn't find ${s.out_web_name} in the current squad - it may have changed since the recommendation was made.`);
      return;
    }
    payload[idx] = { ...payload[idx], player_id: s.in_player_id };
  }
  try {
    await api(`/api/squads/${currentSquadId}`, { method: "PUT", body: JSON.stringify({ players: payload }) });
    document.getElementById("bestTransferModal").hidden = true;
    await loadSquad(currentSquadId);
  } catch (e) {
    alert(`Couldn't apply the transfer(s): ${e.message}`);
  }
});

// --- Price watch (added 2026-08-28) - a
// dedicated list, on top of the per-card arrow badge shipped earlier the same day, so a
// player worth watching doesn't require already knowing their name to find them in the pool.
// watch_status distinctly labeled, not just grouped by direction (fixed 2026-08-28, caught
// live: "need to be clear on players who prices have rised... calafiori was 5.5, now 5.6,
// so he has already risen") - "rise"/"fall" means cost_change_event already moved this
// event (a fact, not a prediction); "_candidate" means it hasn't moved yet but the
// transfer/ownership momentum suggests it's close. Conflating the two under one arrow was
// exactly the gap - a player already at their new price reads very differently from one
// that might still move.
const PRICE_WATCH_STATUS_LABEL = {
  rise: "Already risen this event",
  fall: "Already fallen this event",
  rising_candidate: "Rising candidate — hasn't moved yet",
  falling_candidate: "Falling candidate — hasn't moved yet",
};
// PRICE_WATCH_ICON reused from priceWatchBadge's own definition near the top of this file -
// same icon set, not a second copy.
function renderPriceWatchRow(p) {
  const net = p.net_transfers_event ?? 0;
  const momentum = net > 0 ? `+${net.toLocaleString()}` : net.toLocaleString();
  const ownedTag = p.is_in_my_team
    ? ` <span class="price-watch-owned">owned (${p.owned_by_team_names})</span>`
    : "";
  const already = p.watch_status === "rise" || p.watch_status === "fall";
  const dir = (p.watch_status === "rise" || p.watch_status === "rising_candidate") ? "up" : "down";
  const statusTag = `<span class="price-watch-status price-watch-status-${dir}${already ? " price-watch-status-confirmed" : " price-watch-status-candidate"}">`
    + `${PRICE_WATCH_ICON[p.watch_status] || ""}${PRICE_WATCH_STATUS_LABEL[p.watch_status] || p.watch_status}</span>`;
  return `
    <div class="price-watch-row">
      <span class="price-watch-name">${p.web_name}${ownedTag}</span>
      <span class="price-watch-meta">${p.position_short} · ${p.team_name} · £${Number(p.price).toFixed(1)}m</span>
      ${statusTag}
      <span class="price-watch-momentum" title="Net transfers this event">${momentum} transfers</span>
    </div>`;
}

document.getElementById("priceWatchBtn").addEventListener("click", async () => {
  let resp;
  try {
    resp = await api("/api/price-watch");
  } catch (e) {
    alert(`Couldn't load price watch: ${e.message}`);
    return;
  }
  const risingEl = document.getElementById("priceWatchRising");
  const fallingEl = document.getElementById("priceWatchFalling");
  risingEl.innerHTML = resp.rising.length
    ? resp.rising.map(renderPriceWatchRow).join("")
    : '<p class="price-watch-empty">No rising candidates right now.</p>';
  fallingEl.innerHTML = resp.falling.length
    ? resp.falling.map(renderPriceWatchRow).join("")
    : '<p class="price-watch-empty">No falling candidates right now.</p>';
  document.getElementById("priceWatchModal").hidden = false;
});

document.getElementById("priceWatchCloseBtn").addEventListener("click", () => {
  document.getElementById("priceWatchModal").hidden = true;
});
document.getElementById("priceWatchModal").addEventListener("click", (evt) => {
  if (evt.target.id === "priceWatchModal") evt.target.hidden = true;
});

// Same list-row pattern as renderPriceWatchRow above - would_upgrade_squad/
// upgrade_for_team_name/upgrade_replaces_web_name/points_improvement come from
// rpt__best_differentials cross-referencing rpt__my_transfer_suggestions, so this is the
// answer to "is this differential actually useful to me right now," not just "is this
// player good in the abstract."
function renderDifferentialRow(p) {
  const ownedTag = p.is_in_my_team
    ? ` <span class="price-watch-owned">owned (${p.owned_by_team_names})</span>`
    : "";
  const upgradeTag = p.would_upgrade_squad
    ? `<span class="price-watch-status price-watch-status-up price-watch-status-confirmed">`
      + `Upgrades ${p.upgrade_for_team_name} squad — replaces ${p.upgrade_replaces_web_name} `
      + `(+${Number(p.points_improvement).toFixed(1)} pts)</span>`
    : `<span class="price-watch-status">Not an upgrade for either squad right now</span>`;
  return `
    <div class="price-watch-row">
      <span class="price-watch-name">${p.web_name}${ownedTag}</span>
      <span class="price-watch-meta">${p.position_short} · ${p.team_name} · £${Number(p.price).toFixed(1)}m · ${Number(p.selected_by_percent).toFixed(1)}% owned</span>
      ${upgradeTag}
      <span class="price-watch-momentum" title="Projected points above this position's own established-player average">+${Number(p.points_above_position_average).toFixed(1)} vs position avg</span>
    </div>`;
}

document.getElementById("differentialsBtn").addEventListener("click", async () => {
  let resp;
  try {
    resp = await api("/api/differentials");
  } catch (e) {
    alert(`Couldn't load differentials: ${e.message}`);
    return;
  }
  const listEl = document.getElementById("differentialsList");
  listEl.innerHTML = resp.differentials.length
    ? resp.differentials.map(renderDifferentialRow).join("")
    : '<p class="price-watch-empty">No differentials right now.</p>';
  document.getElementById("differentialsModal").hidden = false;
});

document.getElementById("differentialsCloseBtn").addEventListener("click", () => {
  document.getElementById("differentialsModal").hidden = true;
});
document.getElementById("differentialsModal").addEventListener("click", (evt) => {
  if (evt.target.id === "differentialsModal") evt.target.hidden = true;
});

document.getElementById("newSquadBtn").addEventListener("click", async () => {
  const name = prompt("New squad name:");
  if (!name) return;
  const seedFromReal = confirm(
    "Start this draft from your real current squad?\n\nOK = pre-fill with your real 15 (edit from there to explore specific transfers)\nCancel = start empty"
  );
  try {
    const squad = await api("/api/squads", {
      method: "POST",
      body: JSON.stringify({ name, seed_from_real: seedFromReal }),
    });
    await loadSquadList();
    document.getElementById("squadSelect").value = squad.id;
    await loadSquad(squad.id);
  } catch (e) {
    alert(`Couldn't create squad: ${e.message}`);
  }
});

document.getElementById("renameSquadBtn").addEventListener("click", async () => {
  if (!currentSquadId) return;
  const name = prompt("Rename squad:");
  if (!name) return;
  await api(`/api/squads/${currentSquadId}`, { method: "PUT", body: JSON.stringify({ name }) });
  await loadSquadList();
});

document.getElementById("duplicateSquadBtn").addEventListener("click", async () => {
  if (!currentSquadId) return;
  try {
    const squad = await api(`/api/squads/${currentSquadId}/duplicate`, { method: "POST" });
    await loadSquadList();
    document.getElementById("squadSelect").value = squad.id;
    await loadSquad(squad.id);
  } catch (e) {
    alert(`Couldn't duplicate squad: ${e.message}`);
  }
});

document.getElementById("deleteSquadBtn").addEventListener("click", async () => {
  if (!currentSquadId) return;
  if (currentSquadIsActive) {
    alert("Can't delete the active squad - activate another one first.");
    return;
  }
  if (!confirm("Delete this squad?")) return;
  await api(`/api/squads/${currentSquadId}`, { method: "DELETE" });
  currentSquadId = null;
  await loadSquadList();
  if (squads.length) await loadSquad(squads[0].id);
});

document.getElementById("hideSquadBtn").addEventListener("click", (evt) => {
  const hidden = document.body.classList.toggle("squad-hidden");
  evt.target.textContent = hidden ? "Show my squad" : "Hide my squad";
  evt.target.classList.toggle("active", hidden);
});

function renderChipButtons() {
  document.querySelectorAll("#chipButtons button").forEach((b) => {
    b.classList.toggle("active", b.dataset.chip === activeChip);
  });
}

// Saves immediately (like activate), not held for the main Save button - it's a
// self-contained toggle, not part of an in-progress squad edit.
document.getElementById("chipButtons").addEventListener("click", async (evt) => {
  const btn = evt.target.closest("button[data-chip]");
  if (!btn || !currentSquadId) return;
  const newChip = btn.dataset.chip === activeChip ? null : btn.dataset.chip;
  try {
    await api(`/api/squads/${currentSquadId}`, {
      method: "PUT",
      body: JSON.stringify({ active_chip: newChip }),
    });
    activeChip = newChip;
    renderChipButtons();
    updateProjectionSummary();
    updateRealDiffSummary();
  } catch (e) {
    alert(`Couldn't update chip: ${e.message}`);
  }
});

document.getElementById("saveBtn").addEventListener("click", async () => {
  const players_out = collectPayload();
  try {
    const result = await api(`/api/squads/${currentSquadId}`, {
      method: "PUT",
      body: JSON.stringify({ players: players_out }),
    });
    await loadSquadList();
    alert(
      result.effective_points_warning
        ? `Saved, but effective-points refresh failed (will catch up on the next scheduled run): ${result.effective_points_warning}`
        : "Saved."
    );
  } catch (e) {
    alert(`Save failed: ${e.message}`);
  }
});

document.getElementById("activateBtn").addEventListener("click", async () => {
  if (!currentSquadId) return;
  try {
    const result = await api(`/api/squads/${currentSquadId}/activate`, { method: "POST" });
    await loadSquadList();
    await loadSquad(currentSquadId);
    if (result.effective_points_warning) {
      alert(`Activated, but effective-points refresh failed (will catch up on the next scheduled run): ${result.effective_points_warning}`);
    }
  } catch (e) {
    alert(`Activate failed: ${e.message}`);
  }
});

// --- Player fixtures popup ---
const FDR_LABEL = { 1: "Very easy", 2: "Easy", 3: "Medium", 4: "Hard", 5: "Very hard" };

async function openFixturesModal(playerId) {
  const p = players[playerId];
  if (!p) return;
  document.getElementById("fixtureModalTitle").textContent =
    `${p.web_name} — ${p.team_name} · ${p.position_short}`;

  // Everything the pool row already carries but the compact card has no room for -
  // fitness status (with the news text behind it, not just a tooltip), price, ownership,
  // and the pipeline's own 3-gameweek total, all in one place.
  const metaEl = document.getElementById("fixtureModalMeta");
  const badge = fitnessBadge(p);
  const statChip = (label, value) => `<span class="fixture-meta-stat"><span class="fl-lab">${label}</span>${value}</span>`;
  metaEl.innerHTML = `
    <div class="fixture-meta-row">
      <span class="fixture-meta-status fit-badge fit-${badge ? p.status : "a"}">${badge || "AVAILABLE"}</span>
      <span class="fixture-meta-news" id="fixtureMetaNews"></span>
    </div>
    <div class="fixture-meta-row">
      ${statChip("Price", `£${Number(p.price).toFixed(1)}m`)}
      ${p.ownership !== undefined ? statChip("Owned", `${Number(p.ownership).toFixed(1)}%`) : ""}
      ${p.projected_points !== undefined ? statChip("3-GW total", Number(p.projected_points).toFixed(1)) : ""}
    </div>`;
  // News is free text off the FPL data feed, not something we control the shape of - set as
  // textContent (not interpolated into the innerHTML above) so it can never be read as markup.
  if (p.news) document.getElementById("fixtureMetaNews").textContent = p.news;

  const listEl = document.getElementById("fixtureList");
  listEl.innerHTML = `<p class="fl-lab">Loading…</p>`;
  document.getElementById("fixtureModal").hidden = false;

  // Predicted points only exist for the pipeline's own projection horizon
  // (optimizer_planning_gws, 3 gameweeks) - already on this player's pool row via
  // GW_FIELDS. Fixtures past that horizon show difficulty/venue only, no invented number.
  const pointsByGw = {};
  GW_FIELDS.forEach(([numKey, ptsKey]) => {
    if (p[numKey] !== undefined && p[numKey] !== null) pointsByGw[p[numKey]] = p[ptsKey];
  });

  let fixtures;
  try {
    fixtures = await api(`/api/players/${playerId}/fixtures`);
  } catch (e) {
    listEl.innerHTML = `<p class="fl-lab">Couldn't load fixtures: ${e.message}</p>`;
    return;
  }
  if (!fixtures.length) {
    listEl.innerHTML = `<p class="fl-lab">No upcoming fixtures found.</p>`;
    return;
  }
  listEl.innerHTML = fixtures
    .map((f) => {
      const pts = pointsByGw[f.gameweek];
      return `
        <div class="fixture-row">
          <span class="fixture-gw">GW${f.gameweek}</span>
          <span class="fixture-opp">${f.opponent_name}</span>
          <span class="fixture-venue">${f.is_home ? "HOME" : "AWAY"}</span>
          <span class="fixture-fdr fdr-${f.difficulty}" title="${FDR_LABEL[f.difficulty] || ""} fixture">${f.difficulty}</span>
          <span class="fixture-pts">${pts !== undefined ? Number(pts).toFixed(1) : "—"}<span class="fl-lab">pts</span></span>
        </div>`;
    })
    .join("");
}
document.getElementById("fixtureCloseBtn").addEventListener("click", () => {
  document.getElementById("fixtureModal").hidden = true;
});
document.getElementById("fixtureModal").addEventListener("click", (evt) => {
  if (evt.target.id === "fixtureModal") document.getElementById("fixtureModal").hidden = true;
});

// --- Squad comparison ---
// Same GW-weighted-by-captain math as updateProjectionSummary(), but operating on a
// squad's players straight from the API (is_starting/is_captain fields) rather than the
// DOM - the comparison modal shows other squads that aren't loaded onto the pitch at all.
const COMPARE_MAX = 3;
let compareSelected = [];

// Remaining budget for an arbitrary squad, anchored to your real FPL money the same way the
// main editor's "Remaining" is (updateSummary): your bank, plus the sell price of owned players
// NOT in this squad, minus today's price of squad players you don't own. Returns null when
// there's no real squad to anchor to, so the caller falls back to its own basis. Without this
// the compare modal used `£100m - live squad value`, which goes NEGATIVE once a squad's value
// rises past £100m (real squads do, as players appreciate) - e.g. a draft mirroring your real
// squad showed -£1.8m instead of your actual £1.1m bank.
function anchoredRemaining(squadPlayers) {
  if (!(budgetBasis && budgetBasis.bank !== null && budgetBasis.owned)) return null;
  const sellPriceById = new Map(
    budgetBasis.owned.map((o) => [String(o.player_id), Number(o.sell_price)])
  );
  const placedSet = new Set(squadPlayers.map((p) => String(p.player_id)));
  let soldValue = 0;
  sellPriceById.forEach((sellPrice, id) => {
    if (!placedSet.has(id)) soldValue += sellPrice;
  });
  const boughtCost = squadPlayers
    .filter((p) => !sellPriceById.has(String(p.player_id)))
    .reduce((sum, p) => sum + Number(p.price ?? 0), 0);
  return Number(budgetBasis.bank) + soldValue - boughtCost;
}

function computeProjection(playersList, chip) {
  const cards = chip === "bench_boost" ? playersList : playersList.filter((p) => p.is_starting);
  const captainMultiplier = chip === "triple_captain" ? 3 : 2;
  const gwSums = GW_FIELDS.map(() => 0);
  const gwNumbers = GW_FIELDS.map(() => null);
  const hasGw = GW_FIELDS.map(() => false);
  cards.forEach((p) => {
    GW_FIELDS.forEach(([numKey, ptsKey], i) => {
      if (p[numKey] !== undefined && p[numKey] !== null) {
        hasGw[i] = true;
        gwNumbers[i] = p[numKey];
        gwSums[i] += Number(p[ptsKey]) * (p.is_captain ? captainMultiplier : 1);
      }
    });
  });
  return { gwSums, gwNumbers, hasGw, total: gwSums.reduce((a, b) => a + b, 0) };
}

function renderComparePicker() {
  const picker = document.getElementById("comparePicker");
  picker.innerHTML = squads
    .map((s) => {
      const checked = compareSelected.includes(s.id);
      const disabled = !checked && compareSelected.length >= COMPARE_MAX;
      return `<label><input type="checkbox" data-squad-id="${s.id}" ${checked ? "checked" : ""} ${disabled ? "disabled" : ""}> ${s.name}${s.is_active ? " ★" : ""}</label>`;
    })
    .join("");
}

async function renderCompareResults() {
  const results = document.getElementById("compareResults");
  const includeOptimizer = document.getElementById("compareOptimizerToggle").checked;
  // Any toggle counts, not just the optimizer's (fixed 2026-09-23): ticking only "real"
  // or "AI-tracked" used to hit this early return and show nothing.
  const anyToggle = ["compareOptimizerToggle", "comparePlannedToggle", "compareRealToggle", "compareAiToggle"]
    .some((id) => document.getElementById(id).checked);
  if (!compareSelected.length && !anyToggle) {
    results.innerHTML = `<p class="fl-lab">Pick up to ${COMPARE_MAX} drafts and/or check a toggle above to compare.</p>`;
    return;
  }
  results.innerHTML = `<p class="fl-lab">Loading…</p>`;
  const loaded = await Promise.all(compareSelected.map((id) => api(`/api/squads/${id}`)));
  let optimizerError = null;
  if (includeOptimizer) {
    try {
      loaded.push(await api("/api/optimizer-squad"));
    } catch (e) {
      optimizerError = e.message;
    }
  }
  // The squad you've planned (GET /api/planned-squad), kept apart from the optimizer's
  // daily suggestion above - see that endpoint's docstring.
  const includePlanned = document.getElementById("comparePlannedToggle").checked;
  let plannedError = null;
  if (includePlanned) {
    try {
      loaded.push(await api("/api/planned-squad"));
    } catch (e) {
      plannedError = e.message;
    }
  }
  const includeReal = document.getElementById("compareRealToggle").checked;
  let realError = null;
  if (includeReal) {
    try {
      loaded.push(await api("/api/real-squad"));
    } catch (e) {
      realError = e.message;
    }
  }
  const includeAi = document.getElementById("compareAiToggle").checked;
  let aiError = null;
  if (includeAi) {
    try {
      loaded.push(await api("/api/ai-squad"));
    } catch (e) {
      aiError = e.message;
    }
  }
  if (!loaded.length) {
    results.innerHTML = `<p class="fl-lab">Couldn't load: ${optimizerError || plannedError || realError || aiError}</p>`;
    return;
  }

  const rows = [];
  rows.push(["Squad", ...loaded.map((s) => s.name + (s.is_active ? " ★" : ""))]);
  rows.push(["Squad value", ...loaded.map((s) => `£${Number(s.total_price).toFixed(1)}m`)]);
  rows.push(["Remaining budget", ...loaded.map((s) => {
    const anchored = anchoredRemaining(s.players);
    return `£${(anchored !== null ? anchored : BUDGET - Number(s.total_price)).toFixed(1)}m`;
  })]);
  rows.push(["Squad size", ...loaded.map((s) => `${s.players.length}/15`)]);
  rows.push(["Starting XI", ...loaded.map((s) => `${s.players.filter((p) => p.is_starting).length}/${XI_MAX}`)]);
  rows.push(["Formation", ...loaded.map((s) => {
    const xi = s.players.filter((p) => p.is_starting);
    const c = { DEF: 0, MID: 0, FWD: 0 };
    xi.forEach((p) => { if (c[p.position_short] !== undefined) c[p.position_short]++; });
    return xi.length ? `${c.DEF}-${c.MID}-${c.FWD}` : "—";
  })]);
  rows.push(["Chip planned", ...loaded.map((s) => s.active_chip || "—")]);
  const captains = loaded.map((s) => s.players.find((p) => p.is_captain));
  rows.push(["Captain", ...captains.map((p) => (p ? p.web_name : "—"))]);

  const projections = loaded.map((s) => computeProjection(s.players, s.active_chip));
  GW_FIELDS.forEach((_, i) => {
    if (projections.some((pr) => pr.hasGw[i])) {
      rows.push([
        `GW${projections.find((pr) => pr.hasGw[i]).gwNumbers[i]} projected`,
        ...projections.map((pr, j) => (loaded[j] && projections[j].hasGw[i] ? projections[j].gwSums[i].toFixed(1) : "—")),
      ]);
    }
  });
  rows.push(["Total projected (Starting XI)", ...projections.map((pr) => pr.total.toFixed(1))]);

  // Hit-aware comparison against your real squad (added 2026-08-24, prompted by "the -4
  // point transfer cost should be taken into account"): each loaded squad is diffed
  // independently against the real squad's current 15 - transfers = players that differ,
  // hit_cost = -4 per transfer beyond free_transfers_available. Best-effort: silently
  // skipped (no extra rows) if the real squad or free-transfer data isn't available yet
  // (pre-GW1, or FPL_TEAM_ID unset) rather than failing the whole comparison.
  try {
    const [realSquad, freeTransfers] = await Promise.all([
      api("/api/real-squad"),
      api("/api/free-transfers"),
    ]);
    const realIds = new Set(realSquad.players.map((p) => p.player_id));
    const ft = freeTransfers.free_transfers_available;
    // Wildcard/Free Hit make every transfer free - same chipActive check onSquadChanged
    // already applies to the single-squad hit banner, just per-squad here since each
    // compared draft can have its own planned chip. Labelled explicitly on both rows
    // (not just a matching number) so a wildcard/free-hit squad reads as "no hit charged",
    // not as a coincidence where the hit happened to be 0.
    const chipFreeLabel = (chip) => (chip === "wildcard" ? "wildcard" : chip === "free_hit" ? "free hit" : null);
    rows.push([`Transfers vs real squad (${ft} free)`, ...loaded.map((s) => {
      if (s.id === "real") return "—";
      const loadedIds = new Set(s.players.map((p) => p.player_id));
      const transfersOut = [...realIds].filter((id) => !loadedIds.has(id)).length;
      const chipLabel = chipFreeLabel(s.active_chip);
      return chipLabel ? `${transfersOut} (${chipLabel} - no hit)` : String(transfersOut);
    })]);
    rows.push(["Projected after hit", ...loaded.map((s, j) => {
      if (s.id === "real") return projections[j].total.toFixed(1);
      const chipLabel = chipFreeLabel(s.active_chip);
      if (chipLabel) return `${projections[j].total.toFixed(1)} (no hit - ${chipLabel})`;
      const loadedIds = new Set(s.players.map((p) => p.player_id));
      const transfersOut = [...realIds].filter((id) => !loadedIds.has(id)).length;
      const hitCost = Math.max(0, transfersOut - ft) * 4;
      return (projections[j].total - hitCost).toFixed(1);
    })]);
  } catch (e) {
    // Real squad/free-transfer data not available yet (pre-GW1) - comparison still shows
    // without the hit-aware rows.
  }

  const table = document.createElement("table");
  table.className = "compare-table";
  rows.forEach((row, i) => {
    const tr = document.createElement("tr");
    row.forEach((cell) => {
      const el = document.createElement(i === 0 ? "th" : "td");
      el.textContent = cell;
      tr.appendChild(el);
    });
    table.appendChild(tr);
  });
  results.innerHTML = "";
  if (optimizerError) {
    const warning = document.createElement("p");
    warning.className = "fl-lab";
    warning.textContent = `Couldn't load the optimizer's pick: ${optimizerError}`;
    results.appendChild(warning);
  }
  if (realError) {
    const warning = document.createElement("p");
    warning.className = "fl-lab";
    warning.textContent = `Couldn't load your real squad: ${realError}`;
    results.appendChild(warning);
  }
  results.appendChild(table);
}

document.getElementById("compareBtn").addEventListener("click", () => {
  compareSelected = currentSquadId ? [currentSquadId] : [];
  renderComparePicker();
  renderCompareResults();
  document.getElementById("compareModal").hidden = false;
});
// Every toggle re-renders (fixed 2026-09-23 - the AI-tracked toggle had no listener, so
// ticking it did nothing until something else triggered a refresh).
["compareOptimizerToggle", "comparePlannedToggle", "compareRealToggle", "compareAiToggle"].forEach(
  (id) => document.getElementById(id).addEventListener("change", renderCompareResults)
);
document.getElementById("compareCloseBtn").addEventListener("click", () => {
  document.getElementById("compareModal").hidden = true;
});
document.getElementById("compareModal").addEventListener("click", (evt) => {
  if (evt.target.id === "compareModal") document.getElementById("compareModal").hidden = true;
});
document.getElementById("comparePicker").addEventListener("change", (evt) => {
  const box = evt.target.closest("input[data-squad-id]");
  if (!box) return;
  const id = Number(box.dataset.squadId);
  if (box.checked) {
    if (compareSelected.length >= COMPARE_MAX) { box.checked = false; return; }
    compareSelected.push(id);
  } else {
    compareSelected = compareSelected.filter((sid) => sid !== id);
  }
  renderComparePicker();
  renderCompareResults();
});

// --- Boot ---
(async function init() {
  const pool = await api("/api/players");
  players = Object.fromEntries(pool.map((p) => [p.player_id, p]));
  renderTeamFilterPanel();
  // Non-fatal: without it, updateSummary falls back to the £100m-minus-cost-basis sum.
  try {
    budgetBasis = await api("/api/budget-basis");
  } catch (err) {
    console.warn("budget basis unavailable, falling back to cost-basis budget", err);
  }
  await loadRealDiffContext();
  await loadSquadList();
  if (squads.length) {
    const activeSquad = squads.find((s) => s.is_active);
    const targetId = activeSquad ? activeSquad.id : squads[0].id;
    document.getElementById("squadSelect").value = targetId;
    await loadSquad(targetId);
  } else renderPool();
})();
