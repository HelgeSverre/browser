// Builds a coherent, interactive Alpine.js 3.15.4 service workbench exercising core v3 directives,
// global store, keyboard-navigable dropdown menu with @click.outside, roving-tabindex tabs,
// checkboxes (including indeterminate select-all), accessible toggle switches, search, filtering,
// and sorting. Self-contained with zero external network assets.
import { build } from 'esbuild';

export const alpineWorkbenchExpected =
  '24 of 24 services · 17 healthy · 5 degraded · 2 paused · tab:services';

const SERVICES = [
  { id: 1, name: 'auth-gateway', region: 'eu-north', status: 'healthy', latencyMs: 18, p99Ms: 42, requests: 18420, version: '2.14.1' },
  { id: 2, name: 'billing-worker', region: 'eu-west', status: 'degraded', latencyMs: 164, p99Ms: 410, requests: 4190, version: '1.9.4' },
  { id: 3, name: 'cache-router', region: 'us-east', status: 'healthy', latencyMs: 7, p99Ms: 19, requests: 92310, version: '4.2.0' },
  { id: 4, name: 'catalog-api', region: 'eu-north', status: 'healthy', latencyMs: 24, p99Ms: 63, requests: 27450, version: '3.6.2' },
  { id: 5, name: 'checkout-service', region: 'eu-west', status: 'healthy', latencyMs: 39, p99Ms: 95, requests: 11280, version: '5.1.0' },
  { id: 6, name: 'config-sync', region: 'us-east', status: 'healthy', latencyMs: 14, p99Ms: 31, requests: 6530, version: '2.3.8' },
  { id: 7, name: 'digest-mailer', region: 'eu-north', status: 'paused', latencyMs: 0, p99Ms: 0, requests: 0, version: '1.4.0' },
  { id: 8, name: 'edge-proxy', region: 'ap-south', status: 'healthy', latencyMs: 11, p99Ms: 28, requests: 128940, version: '6.0.3' },
  { id: 9, name: 'event-ingestor', region: 'us-east', status: 'degraded', latencyMs: 142, p99Ms: 380, requests: 43210, version: '3.1.5' },
  { id: 10, name: 'export-jobs', region: 'eu-west', status: 'paused', latencyMs: 0, p99Ms: 0, requests: 0, version: '1.11.2' },
  { id: 11, name: 'feature-flags', region: 'eu-north', status: 'healthy', latencyMs: 9, p99Ms: 22, requests: 61840, version: '2.8.0' },
  { id: 12, name: 'feed-ranker', region: 'ap-south', status: 'healthy', latencyMs: 51, p99Ms: 124, requests: 15920, version: '3.4.1' },
  { id: 13, name: 'identity-store', region: 'eu-north', status: 'healthy', latencyMs: 21, p99Ms: 49, requests: 34110, version: '4.5.2' },
  { id: 14, name: 'image-resizer', region: 'eu-west', status: 'degraded', latencyMs: 218, p99Ms: 540, requests: 8740, version: '2.0.9' },
  { id: 15, name: 'invoice-pdf', region: 'us-east', status: 'healthy', latencyMs: 88, p99Ms: 195, requests: 2380, version: '1.7.6' },
  { id: 16, name: 'ledger-writer', region: 'eu-north', status: 'healthy', latencyMs: 32, p99Ms: 74, requests: 9410, version: '3.12.0' },
  { id: 17, name: 'metrics-collector', region: 'us-east', status: 'healthy', latencyMs: 16, p99Ms: 38, requests: 74560, version: '5.3.1' },
  { id: 18, name: 'notification-hub', region: 'ap-south', status: 'degraded', latencyMs: 185, p99Ms: 460, requests: 12640, version: '2.11.4' },
  { id: 19, name: 'orders-api', region: 'eu-west', status: 'healthy', latencyMs: 44, p99Ms: 108, requests: 19830, version: '4.1.2' },
  { id: 20, name: 'profile-service', region: 'eu-north', status: 'healthy', latencyMs: 19, p99Ms: 45, requests: 31290, version: '3.9.0' },
  { id: 21, name: 'queue-scheduler', region: 'us-east', status: 'healthy', latencyMs: 27, p99Ms: 68, requests: 14050, version: '2.6.3' },
  { id: 22, name: 'search-index', region: 'ap-south', status: 'degraded', latencyMs: 129, p99Ms: 332, requests: 28760, version: '4.8.1' },
  { id: 23, name: 'session-vault', region: 'eu-west', status: 'healthy', latencyMs: 12, p99Ms: 29, requests: 55620, version: '3.3.7' },
  { id: 24, name: 'webhook-relay', region: 'ap-south', status: 'healthy', latencyMs: 36, p99Ms: 89, requests: 17310, version: '2.10.0' },
];

const css = `
:root {
  --bg: #f4f6fb;
  --surface: #ffffff;
  --surface-subtle: #f8fafd;
  --border: #d7dfec;
  --border-strong: #b7c4d8;
  --text: #142033;
  --muted: #52627b;
  --accent: #2563eb;
  --accent-hover: #1d4ed8;
  --accent-soft: #e8f0ff;
  --focus: #d97706;
  --ok-bg: #dcfce7;
  --ok-fg: #166534;
  --warn-bg: #fef3c7;
  --warn-fg: #92400e;
  --pause-bg: #e2e8f0;
  --pause-fg: #334155;
  --shadow: 0 12px 30px rgba(15, 23, 42, 0.14);
}
.theme-dark {
  --bg: #0f172a;
  --surface: #162235;
  --surface-subtle: #1c2a42;
  --border: #2c3e59;
  --border-strong: #41587a;
  --text: #eef3fb;
  --muted: #9eb0ca;
  --accent: #60a5fa;
  --accent-hover: #93c5fd;
  --accent-soft: #1e3354;
  --focus: #fbbf24;
  --ok-bg: #14532d;
  --ok-fg: #bbf7d0;
  --warn-bg: #78350f;
  --warn-fg: #fde68a;
  --pause-bg: #334155;
  --pause-fg: #e2e8f0;
  --shadow: 0 14px 36px rgba(2, 6, 23, 0.55);
}
* { box-sizing: border-box; }
[x-cloak] { display: none !important; }
html, body { margin: 0; padding: 0; }
body {
  font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  background: var(--bg);
  color: var(--text);
  min-height: 100vh;
}
.shell {
  max-width: 1180px;
  margin: 0 auto;
  padding: 28px 24px 48px;
}
header.topbar {
  display: flex;
  flex-wrap: wrap;
  align-items: flex-start;
  justify-content: space-between;
  gap: 16px;
  margin-bottom: 20px;
}
h1 {
  margin: 0;
  font-size: 24px;
  line-height: 1.2;
  letter-spacing: -0.02em;
}
.subtitle {
  margin: 6px 0 0;
  color: var(--muted);
  font-size: 13px;
}
.topbar-actions {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
}
.status-pill {
  display: inline-block;
  padding: 6px 12px;
  border-radius: 999px;
  background: var(--surface);
  border: 1px solid var(--border);
  color: var(--muted);
  font-size: 12px;
  font-variant-numeric: tabular-nums;
}
.kpi-row {
  display: grid;
  grid-template-columns: repeat(4, minmax(140px, 1fr));
  gap: 12px;
  margin-bottom: 20px;
}
.kpi {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 12px 16px;
}
.kpi-label { font-size: 12px; color: var(--muted); margin-bottom: 2px; }
.kpi-value { font-size: 22px; font-weight: 650; font-variant-numeric: tabular-nums; }
.card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  overflow: visible;
}
.tablist {
  display: flex;
  gap: 4px;
  padding: 8px 12px 0;
  border-bottom: 1px solid var(--border);
}
.tab {
  appearance: none;
  border: 0;
  border-bottom: 2px solid transparent;
  background: transparent;
  color: var(--muted);
  font: inherit;
  font-weight: 560;
  padding: 10px 14px;
  cursor: pointer;
  border-radius: 6px 6px 0 0;
  display: inline-flex;
  align-items: center;
  gap: 8px;
}
.tab:hover { color: var(--text); background: var(--surface-subtle); }
.tab[aria-selected="true"] {
  color: var(--accent);
  border-bottom-color: var(--accent);
}
.badge {
  display: inline-block;
  min-width: 20px;
  padding: 1px 6px;
  border-radius: 999px;
  background: var(--accent-soft);
  color: var(--accent);
  font-size: 11px;
  font-weight: 600;
  text-align: center;
  font-variant-numeric: tabular-nums;
}
.panel { padding: 16px 18px 18px; }
.toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px 14px;
  margin-bottom: 14px;
}
.search-wrap {
  position: relative;
  flex: 1 1 220px;
  max-width: 320px;
}
.search-input, .select-input {
  width: 100%;
  height: 36px;
  padding: 0 32px 0 12px;
  border: 1px solid var(--border-strong);
  border-radius: 8px;
  background: var(--surface);
  color: var(--text);
  font: inherit;
}
.select-input { width: auto; min-width: 140px; padding-right: 12px; }
.clear-btn {
  position: absolute;
  right: 6px;
  top: 5px;
  width: 26px;
  height: 26px;
  border: 0;
  border-radius: 6px;
  background: transparent;
  color: var(--muted);
  cursor: pointer;
  font-size: 16px;
  line-height: 1;
}
.clear-btn:hover { background: var(--surface-subtle); color: var(--text); }
.checkbox-group {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
  border: 0;
  padding: 0;
  margin: 0;
}
.check-label {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 13px;
  cursor: pointer;
  user-select: none;
}
.check-label input[type="checkbox"] {
  width: 15px;
  height: 15px;
  accent-color: var(--accent);
  cursor: pointer;
}
.btn {
  appearance: none;
  height: 36px;
  padding: 0 14px;
  border: 1px solid var(--border-strong);
  border-radius: 8px;
  background: var(--surface);
  color: var(--text);
  font: inherit;
  font-weight: 540;
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 6px;
}
.btn:hover { background: var(--surface-subtle); }
.btn-primary {
  background: var(--accent);
  border-color: var(--accent);
  color: #ffffff;
}
.theme-dark .btn-primary { color: #0f172a; }
.btn-primary:hover { background: var(--accent-hover); border-color: var(--accent-hover); }
.menu-wrap { position: relative; margin-left: auto; }
.menu-list {
  position: absolute;
  right: 0;
  top: calc(100% + 6px);
  min-width: 230px;
  padding: 6px;
  margin: 0;
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: 10px;
  box-shadow: var(--shadow);
  z-index: 20;
  transition: opacity 120ms ease, transform 120ms ease;
}
.menu-item {
  appearance: none;
  width: 100%;
  text-align: left;
  border: 0;
  background: transparent;
  color: var(--text);
  font: inherit;
  padding: 8px 10px;
  border-radius: 6px;
  cursor: pointer;
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
}
.menu-item:hover, .menu-item:focus { background: var(--accent-soft); color: var(--accent); outline: none; }
.menu-item:focus-visible { outline: 2px solid var(--focus); outline-offset: -2px; }
.menu-sep { height: 1px; background: var(--border); margin: 5px 6px; }
.menu-hint { font-size: 11px; color: var(--muted); }
.table-wrap {
  overflow-x: auto;
  border: 1px solid var(--border);
  border-radius: 8px;
}
table {
  width: 100%;
  border-collapse: collapse;
  font-variant-numeric: tabular-nums;
}
thead th {
  text-align: left;
  padding: 0;
  background: var(--surface-subtle);
  border-bottom: 1px solid var(--border);
  color: var(--muted);
  font-size: 12px;
  font-weight: 600;
  white-space: nowrap;
}
.th-check { width: 42px; padding: 10px 12px !important; }
.sort-btn {
  appearance: none;
  width: 100%;
  border: 0;
  background: transparent;
  color: inherit;
  font: inherit;
  font-weight: 600;
  padding: 10px 12px;
  text-align: left;
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 6px;
}
.sort-btn:hover { color: var(--text); }
.sort-btn.num { justify-content: flex-end; }
tbody td {
  padding: 10px 12px;
  border-bottom: 1px solid var(--border);
  vertical-align: middle;
}
.compact tbody td { padding: 6px 12px; }
tbody tr:last-child td { border-bottom: 0; }
tbody tr:hover { background: var(--surface-subtle); }
tbody tr.is-selected { background: var(--accent-soft); }
.num { text-align: right; }
.svc-name { font-weight: 600; }
.svc-ver { color: var(--muted); font-size: 12px; }
.pill {
  display: inline-block;
  padding: 2px 9px;
  border-radius: 999px;
  font-size: 12px;
  font-weight: 560;
}
.pill-healthy { background: var(--ok-bg); color: var(--ok-fg); }
.pill-degraded { background: var(--warn-bg); color: var(--warn-fg); }
.pill-paused { background: var(--pause-bg); color: var(--pause-fg); }
.empty-state {
  padding: 36px 16px;
  text-align: center;
  color: var(--muted);
}
.empty-state p { margin: 0 0 12px; }
.log-list {
  list-style: none;
  margin: 0;
  padding: 0;
  border: 1px solid var(--border);
  border-radius: 8px;
}
.log-item {
  display: flex;
  justify-content: space-between;
  gap: 16px;
  padding: 10px 14px;
  border-bottom: 1px solid var(--border);
  font-size: 13px;
}
.log-item:last-child { border-bottom: 0; }
.log-meta { color: var(--muted); font-size: 12px; white-space: nowrap; font-variant-numeric: tabular-nums; }
.prefs-grid {
  display: grid;
  gap: 12px;
  max-width: 620px;
}
.pref-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 20px;
  padding: 14px 16px;
  border: 1px solid var(--border);
  border-radius: 10px;
  background: var(--surface-subtle);
}
.pref-title { font-weight: 600; display: block; }
.pref-desc { font-size: 12px; color: var(--muted); display: block; margin-top: 2px; }
.switch-input {
  appearance: none;
  -webkit-appearance: none;
  position: relative;
  flex: 0 0 auto;
  width: 44px;
  height: 24px;
  border-radius: 999px;
  background: var(--border-strong);
  border: 0;
  margin: 0;
  cursor: pointer;
  transition: background 140ms ease;
}
.switch-input::after {
  content: "";
  position: absolute;
  top: 3px;
  left: 3px;
  width: 18px;
  height: 18px;
  border-radius: 999px;
  background: #ffffff;
  transition: transform 140ms ease;
}
.switch-input:checked { background: var(--accent); }
.switch-input:checked::after { transform: translateX(20px); }
.store-summary {
  margin-top: 16px;
  padding: 12px 14px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: var(--surface);
  font-size: 12px;
  color: var(--muted);
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
}
.sr-only {
  position: absolute;
  width: 1px;
  height: 1px;
  padding: 0;
  margin: -1px;
  overflow: hidden;
  clip-path: inset(50%);
  white-space: nowrap;
  border: 0;
}
button:focus-visible, input:focus-visible, select:focus-visible {
  outline: 3px solid var(--focus);
  outline-offset: 2px;
}
.enter-start { opacity: 0; transform: translateY(-4px) scale(0.98); }
.enter-end { opacity: 1; transform: translateY(0) scale(1); }
.leave-start { opacity: 1; transform: translateY(0) scale(1); }
.leave-end { opacity: 0; transform: translateY(-4px) scale(0.98); }
.toolbar-meta { font-size: 12px; color: var(--muted); margin-top: 10px; display: flex; justify-content: space-between; flex-wrap: wrap; gap: 8px; }
@media (max-width: 760px) {
  .kpi-row { grid-template-columns: repeat(2, minmax(120px, 1fr)); }
  .menu-wrap { margin-left: 0; }
}
`;

const bodyHtml = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Alpine.js Service Workbench</title>
  <style>${css}</style>
</head>
<body x-data="workbench" :class="{ 'theme-dark': $store.prefs.dark, compact: $store.prefs.compact }" @workbench-event.window="recordEvent($event.detail)">
  <div id="root" class="shell">
    <header class="topbar">
      <div>
        <h1>Service Workbench</h1>
        <p class="subtitle">Alpine.js 3.15.4 interactive harness — dropdown keyboard nav, click-outside, tabs, checkboxes, switches, search, filtering, and sorting.</p>
      </div>
      <div class="topbar-actions">
        <output id="alpine-status" class="status-pill" aria-live="polite" x-cloak x-text="statusSummary">Loading…</output>
        <label class="check-label" x-id="['top-dark']">
          <span>Dark</span>
          <input class="switch-input" type="checkbox" role="switch" :id="$id('top-dark')" :checked="$store.prefs.dark" :aria-checked="String($store.prefs.dark)" @change="$store.prefs.toggle('dark', $event.target.checked); $dispatch('workbench-event', 'Dark mode ' + ($store.prefs.dark ? 'enabled' : 'disabled'))">
        </label>
      </div>
    </header>

    <main>
      <section class="kpi-row" aria-label="Service summary">
        <div class="kpi"><div class="kpi-label">Visible</div><div class="kpi-value" x-text="filteredRows.length">24</div></div>
        <div class="kpi"><div class="kpi-label">Healthy</div><div class="kpi-value" x-text="healthyCount">17</div></div>
        <div class="kpi"><div class="kpi-label">Degraded</div><div class="kpi-value" x-text="degradedCount">5</div></div>
        <div class="kpi"><div class="kpi-label">Selected</div><div class="kpi-value" x-text="selected.length">0</div></div>
      </section>

      <div class="card">
        <div class="tablist" role="tablist" aria-label="Workbench sections" @keydown="onTabKeydown($event)">
          <button type="button" role="tab" class="tab" id="tab-services" :aria-selected="String(activeTab === 'services')" :tabindex="activeTab === 'services' ? 0 : -1" aria-selected="true" x-ref="tabServices" @click="setTab('services')">
            Services <span class="badge" x-text="filteredRows.length">24</span>
          </button>
          <button type="button" role="tab" class="tab" id="tab-activity" :aria-selected="String(activeTab === 'activity')" :tabindex="activeTab === 'activity' ? 0 : -1" aria-selected="false" tabindex="-1" x-ref="tabActivity" @click="setTab('activity')">
            Activity Log <span class="badge" x-text="activity.length">1</span>
          </button>
          <button type="button" role="tab" class="tab" id="tab-prefs" :aria-selected="String(activeTab === 'prefs')" :tabindex="activeTab === 'prefs' ? 0 : -1" aria-selected="false" tabindex="-1" x-ref="tabPrefs" @click="setTab('prefs')">
            Preferences
          </button>
        </div>

        <div class="panel" role="tabpanel" id="panel-services" aria-labelledby="tab-services" :hidden="activeTab !== 'services'">
          <div class="toolbar">
            <div class="search-wrap" x-id="['service-search']">
              <label class="sr-only" :for="$id('service-search')">Search services</label>
              <input class="search-input" type="search" :id="$id('service-search')" placeholder="Search name, region, version…" x-model.debounce.120ms="query" @keydown.escape="query = ''">
              <button type="button" class="clear-btn" aria-label="Clear search" x-show="query.length > 0" x-cloak @click="query = ''">&times;</button>
            </div>

            <label class="sr-only" for="region-filter">Filter by region</label>
            <select id="region-filter" class="select-input" x-model="region">
              <option value="all">All regions</option>
              <template x-for="r in regions" :key="r">
                <option :value="r" x-text="r"></option>
              </template>
            </select>

            <fieldset class="checkbox-group">
              <legend class="sr-only">Filter by status</legend>
              <label class="check-label"><input type="checkbox" value="healthy" x-model="statusFilters"> Healthy</label>
              <label class="check-label"><input type="checkbox" value="degraded" x-model="statusFilters"> Degraded</label>
              <label class="check-label"><input type="checkbox" value="paused" x-model="statusFilters"> Paused</label>
            </fieldset>

            <div class="menu-wrap" x-id="['actions-menu']" @click.outside="closeMenu(false)" @keydown.escape.window="if (menuOpen) closeMenu(true)">
              <button
                type="button"
                class="btn btn-primary"
                x-ref="menuTrigger"
                aria-haspopup="menu"
                :aria-expanded="String(menuOpen)"
                :aria-controls="$id('actions-menu')"
                @click="toggleMenu()"
                @keydown.arrow-down.prevent="openMenu(0)"
                @keydown.arrow-up.prevent="openMenu(menuItems.length - 1)"
                @keydown.escape.prevent="closeMenu(true)"
              >
                Actions <span aria-hidden="true" x-text="menuOpen ? '▴' : '▾'">▾</span>
              </button>

              <div
                class="menu-list"
                role="menu"
                :id="$id('actions-menu')"
                x-ref="menuList"
                x-show="menuOpen"
                x-cloak
                x-transition:enter-start="enter-start"
                x-transition:enter-end="enter-end"
                x-transition:leave-start="leave-start"
                x-transition:leave-end="leave-end"
                @keydown.arrow-down.prevent="moveMenu(1)"
                @keydown.arrow-up.prevent="moveMenu(-1)"
                @keydown.home.prevent="focusMenuItem(0)"
                @keydown.end.prevent="focusMenuItem(menuItems.length - 1)"
                @keydown.tab="closeMenu(false)"
              >
                <template x-for="(item, index) in menuItems" :key="item.id">
                  <div>
                    <div class="menu-sep" role="separator" x-show="item.divider"></div>
                    <button
                      type="button"
                      role="menuitem"
                      class="menu-item"
                      :data-menu-index="index"
                      @click="runMenuAction(item.id)"
                      @keydown.enter.prevent="runMenuAction(item.id)"
                      @keydown.space.prevent="runMenuAction(item.id)"
                    >
                      <span x-text="item.label"></span>
                      <span class="menu-hint" x-text="item.hint"></span>
                    </button>
                  </div>
                </template>
              </div>
            </div>
          </div>

          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th class="th-check">
                    <label class="sr-only" for="select-all-rows">Select all visible services</label>
                    <input id="select-all-rows" type="checkbox" x-ref="selectAll" :checked="allVisibleSelected" x-effect="$el.indeterminate = selectedVisibleCount > 0 && selectedVisibleCount < filteredRows.length" @change="toggleAllVisible($event.target.checked)">
                  </th>
                  <th :aria-sort="ariaSort('name')"><button type="button" class="sort-btn" @click="sortBy('name')">Service <span aria-hidden="true" x-text="sortIndicator('name')"></span></button></th>
                  <th :aria-sort="ariaSort('region')"><button type="button" class="sort-btn" @click="sortBy('region')">Region <span aria-hidden="true" x-text="sortIndicator('region')"></span></button></th>
                  <th :aria-sort="ariaSort('status')"><button type="button" class="sort-btn" @click="sortBy('status')">Status <span aria-hidden="true" x-text="sortIndicator('status')"></span></button></th>
                  <th :aria-sort="ariaSort('latencyMs')"><button type="button" class="sort-btn num" @click="sortBy('latencyMs')">Avg ms <span aria-hidden="true" x-text="sortIndicator('latencyMs')"></span></button></th>
                  <th x-show="$store.prefs.showP99" :aria-sort="ariaSort('p99Ms')"><button type="button" class="sort-btn num" @click="sortBy('p99Ms')">P99 ms <span aria-hidden="true" x-text="sortIndicator('p99Ms')"></span></button></th>
                  <th :aria-sort="ariaSort('requests')"><button type="button" class="sort-btn num" @click="sortBy('requests')">Req/min <span aria-hidden="true" x-text="sortIndicator('requests')"></span></button></th>
                </tr>
              </thead>
              <tbody>
                <template x-for="row in filteredRows" :key="row.id">
                  <tr :class="{ 'is-selected': selected.includes(String(row.id)) }">
                    <td>
                      <label class="sr-only" :for="'sel-' + row.id" x-text="'Select ' + row.name"></label>
                      <input :id="'sel-' + row.id" type="checkbox" :value="String(row.id)" x-model="selected">
                    </td>
                    <td>
                      <div class="svc-name" x-text="row.name"></div>
                      <div class="svc-ver" x-text="'v' + row.version"></div>
                    </td>
                    <td x-text="row.region"></td>
                    <td><span class="pill" :class="'pill-' + row.status" x-text="row.status"></span></td>
                    <td class="num" x-text="row.status === 'paused' ? '—' : row.latencyMs"></td>
                    <td class="num" x-show="$store.prefs.showP99" x-text="row.status === 'paused' ? '—' : row.p99Ms"></td>
                    <td class="num" x-text="row.requests.toLocaleString('en-US')"></td>
                  </tr>
                </template>
              </tbody>
            </table>
            <template x-if="filteredRows.length === 0">
              <div class="empty-state">
                <p>No services match the current search and filter criteria.</p>
                <button type="button" class="btn" @click="resetFilters()">Reset filters &amp; sort</button>
              </div>
            </template>
          </div>

          <div class="toolbar-meta">
            <span x-text="selected.length + ' selected · sorted by ' + sortKey + ' (' + sortDir + ')'"></span>
            <span x-text="'Last action: ' + $store.prefs.lastAction"></span>
          </div>
        </div>

        <div class="panel" role="tabpanel" id="panel-activity" aria-labelledby="tab-activity" hidden :hidden="activeTab !== 'activity'">
          <div class="toolbar">
            <button type="button" class="btn" @click="clearActivity()" :disabled="activity.length === 0">Clear log</button>
            <span class="menu-hint">Populated reactively via <code>$watch</code>, <code>x-effect</code>, and <code>$dispatch</code>.</span>
          </div>
          <ul class="log-list">
            <template x-for="entry in activity" :key="entry.id">
              <li class="log-item">
                <span x-text="entry.message"></span>
                <span class="log-meta" x-text="entry.meta"></span>
              </li>
            </template>
          </ul>
          <template x-if="activity.length === 0">
            <div class="empty-state"><p>No activity recorded yet. Try changing a filter, tab, or toggle.</p></div>
          </template>
        </div>

        <div class="panel" role="tabpanel" id="panel-prefs" aria-labelledby="tab-prefs" hidden :hidden="activeTab !== 'prefs'">
          <div class="prefs-grid">
            <div class="pref-row" x-id="['pref-dark']">
              <label :for="$id('pref-dark')">
                <span class="pref-title">Dark theme</span>
                <span class="pref-desc">Toggles global <code>$store.prefs.dark</code> CSS custom properties across all tabs.</span>
              </label>
              <input class="switch-input" type="checkbox" role="switch" :id="$id('pref-dark')" :checked="$store.prefs.dark" :aria-checked="String($store.prefs.dark)" @change="$store.prefs.toggle('dark', $event.target.checked); $dispatch('workbench-event', 'Dark theme: ' + ($store.prefs.dark ? 'on' : 'off'))">
            </div>

            <div class="pref-row" x-id="['pref-compact']">
              <label :for="$id('pref-compact')">
                <span class="pref-title">Compact table rows</span>
                <span class="pref-desc">Reduces vertical row padding via reactive class binding on <code>body</code>.</span>
              </label>
              <input class="switch-input" type="checkbox" role="switch" :id="$id('pref-compact')" :checked="$store.prefs.compact" :aria-checked="String($store.prefs.compact)" @change="$store.prefs.toggle('compact', $event.target.checked); $dispatch('workbench-event', 'Compact rows: ' + ($store.prefs.compact ? 'on' : 'off'))">
            </div>

            <div class="pref-row" x-id="['pref-p99']">
              <label :for="$id('pref-p99')">
                <span class="pref-title">Show P99 latency column</span>
                <span class="pref-desc">Controls table header and cell visibility with <code>x-show</code>.</span>
              </label>
              <input class="switch-input" type="checkbox" role="switch" :id="$id('pref-p99')" :checked="$store.prefs.showP99" :aria-checked="String($store.prefs.showP99)" @change="$store.prefs.toggle('showP99', $event.target.checked); $dispatch('workbench-event', 'P99 column: ' + ($store.prefs.showP99 ? 'shown' : 'hidden'))">
            </div>

            <div class="pref-row" x-id="['pref-alerts']">
              <label :for="$id('pref-alerts')">
                <span class="pref-title">Alerts only mode</span>
                <span class="pref-desc">Filters the Services table to degraded services when enabled.</span>
              </label>
              <input class="switch-input" type="checkbox" role="switch" :id="$id('pref-alerts')" :checked="$store.prefs.alertsOnly" :aria-checked="String($store.prefs.alertsOnly)" @change="setAlertsOnly($event.target.checked)">
            </div>
          </div>

          <div class="store-summary" x-text="'$store.prefs = ' + JSON.stringify({ dark: $store.prefs.dark, compact: $store.prefs.compact, showP99: $store.prefs.showP99, alertsOnly: $store.prefs.alertsOnly, lastAction: $store.prefs.lastAction })"></div>
        </div>
      </div>
    </main>
  </div>
  <script type="module" src="./app.js"></script>
</body>
</html>
`;

const appScript = `
import Alpine from 'alpinejs';

const SERVICES = ${JSON.stringify(SERVICES)};

Alpine.store('prefs', {
  dark: false,
  compact: false,
  showP99: true,
  alertsOnly: false,
  lastAction: 'ready',
  toggle(key, value) {
    this[key] = typeof value === 'boolean' ? value : !this[key];
    this.lastAction = key + '=' + String(this[key]);
  },
});

Alpine.data('workbench', () => ({
  services: SERVICES,
  regions: ['eu-north', 'eu-west', 'us-east', 'ap-south'],
  activeTab: 'services',
  query: '',
  region: 'all',
  statusFilters: ['healthy', 'degraded', 'paused'],
  sortKey: 'name',
  sortDir: 'asc',
  selected: [],
  menuOpen: false,
  menuIndex: -1,
  nextEventId: 2,
  activity: [{ id: 1, message: 'Workbench initialized with 24 services', meta: 'init' }],
  menuItems: [
    { id: 'select-visible', label: 'Select all visible', hint: 'S', divider: false },
    { id: 'clear-selection', label: 'Clear selection', hint: 'C', divider: false },
    { id: 'degraded-only', label: 'Filter degraded only', hint: '!', divider: true },
    { id: 'all-statuses', label: 'Show all statuses', hint: 'A', divider: false },
    { id: 'reset', label: 'Reset filters & sort', hint: 'R', divider: true },
  ],

  init() {
    this.$watch('query', (val) => this.recordEvent('Search updated: "' + (val || '') + '"'));
    this.$watch('region', (val) => this.recordEvent('Region filter: ' + val));
    this.$watch('activeTab', (val) => this.recordEvent('Switched tab to ' + val));
  },

  get filteredRows() {
    const term = this.query.trim().toLowerCase();
    const list = this.services.filter((row) => {
      if (this.region !== 'all' && row.region !== this.region) return false;
      if (!this.statusFilters.includes(row.status)) return false;
      if (term) {
        const hay = (row.name + ' ' + row.region + ' ' + row.status + ' v' + row.version).toLowerCase();
        if (!hay.includes(term)) return false;
      }
      return true;
    });
    const key = this.sortKey;
    const dir = this.sortDir === 'asc' ? 1 : -1;
    return list.slice().sort((a, b) => {
      const av = a[key];
      const bv = b[key];
      if (typeof av === 'number' && typeof bv === 'number') return (av - bv) * dir;
      return String(av).localeCompare(String(bv)) * dir;
    });
  },

  get healthyCount() {
    return this.filteredRows.filter((row) => row.status === 'healthy').length;
  },

  get degradedCount() {
    return this.filteredRows.filter((row) => row.status === 'degraded').length;
  },

  get pausedCount() {
    return this.filteredRows.filter((row) => row.status === 'paused').length;
  },

  get selectedVisibleCount() {
    const visible = this.filteredRows;
    return visible.filter((row) => this.selected.includes(String(row.id))).length;
  },

  get allVisibleSelected() {
    const visible = this.filteredRows;
    return visible.length > 0 && this.selectedVisibleCount === visible.length;
  },

  get statusSummary() {
    return this.filteredRows.length + ' of ' + this.services.length + ' services · '
      + this.healthyCount + ' healthy · '
      + this.degradedCount + ' degraded · '
      + this.pausedCount + ' paused · tab:' + this.activeTab;
  },

  recordEvent(message) {
    this.activity.unshift({
      id: this.nextEventId++,
      message,
      meta: '#' + (this.nextEventId - 1),
    });
    if (this.activity.length > 30) this.activity.length = 30;
    this.$store.prefs.lastAction = message;
  },

  clearActivity() {
    this.activity = [];
    this.$store.prefs.lastAction = 'cleared activity log';
  },

  setTab(tab, focusTab = false) {
    this.activeTab = tab;
    if (focusTab) {
      this.$nextTick(() => {
        const map = { services: this.$refs.tabServices, activity: this.$refs.tabActivity, prefs: this.$refs.tabPrefs };
        map[tab]?.focus();
      });
    }
  },

  onTabKeydown(event) {
    const order = ['services', 'activity', 'prefs'];
    const current = order.indexOf(this.activeTab);
    if (event.key === 'ArrowRight') {
      event.preventDefault();
      this.setTab(order[(current + 1) % order.length], true);
    } else if (event.key === 'ArrowLeft') {
      event.preventDefault();
      this.setTab(order[(current - 1 + order.length) % order.length], true);
    } else if (event.key === 'Home') {
      event.preventDefault();
      this.setTab(order[0], true);
    } else if (event.key === 'End') {
      event.preventDefault();
      this.setTab(order[order.length - 1], true);
    }
  },

  sortBy(key) {
    if (this.sortKey === key) {
      this.sortDir = this.sortDir === 'asc' ? 'desc' : 'asc';
    } else {
      this.sortKey = key;
      this.sortDir = typeof this.services[0]?.[key] === 'number' ? 'desc' : 'asc';
    }
    this.recordEvent('Sorted by ' + this.sortKey + ' (' + this.sortDir + ')');
  },

  ariaSort(key) {
    if (this.sortKey !== key) return 'none';
    return this.sortDir === 'asc' ? 'ascending' : 'descending';
  },

  sortIndicator(key) {
    if (this.sortKey !== key) return '↕';
    return this.sortDir === 'asc' ? '↑' : '↓';
  },

  toggleAllVisible(checked) {
    const visible = this.filteredRows.map((row) => String(row.id));
    if (checked) {
      this.selected = Array.from(new Set([...this.selected, ...visible]));
    } else {
      this.selected = this.selected.filter((id) => !visible.includes(id));
    }
    this.recordEvent((checked ? 'Selected ' : 'Deselected ') + visible.length + ' visible rows');
  },

  setAlertsOnly(on) {
    this.$store.prefs.toggle('alertsOnly', on);
    this.statusFilters = on ? ['degraded'] : ['healthy', 'degraded', 'paused'];
    this.recordEvent('Alerts only: ' + (on ? 'on' : 'off'));
  },

  toggleMenu() {
    if (this.menuOpen) this.closeMenu(true);
    else this.openMenu(0);
  },

  openMenu(index = 0) {
    this.menuOpen = true;
    this.menuIndex = index;
    this.$nextTick(() => this.focusMenuItem(index));
  },

  closeMenu(restoreFocus = false) {
    if (!this.menuOpen) return;
    this.menuOpen = false;
    this.menuIndex = -1;
    if (restoreFocus) {
      this.$nextTick(() => this.$refs.menuTrigger?.focus());
    }
  },

  menuButtons() {
    return Array.from(this.$refs.menuList?.querySelectorAll('[role="menuitem"]') ?? []);
  },

  focusMenuItem(index) {
    const items = this.menuButtons();
    if (!items.length) return;
    const clamped = ((index % items.length) + items.length) % items.length;
    this.menuIndex = clamped;
    items[clamped].focus();
  },

  moveMenu(delta) {
    this.focusMenuItem(this.menuIndex + delta);
  },

  runMenuAction(id) {
    if (id === 'select-visible') {
      this.toggleAllVisible(true);
    } else if (id === 'clear-selection') {
      this.selected = [];
      this.recordEvent('Cleared selection');
    } else if (id === 'degraded-only') {
      this.statusFilters = ['degraded'];
      this.$store.prefs.alertsOnly = true;
      this.recordEvent('Filtered degraded services');
    } else if (id === 'all-statuses') {
      this.statusFilters = ['healthy', 'degraded', 'paused'];
      this.$store.prefs.alertsOnly = false;
      this.recordEvent('Showing all statuses');
    } else if (id === 'reset') {
      this.resetFilters();
    }
    this.closeMenu(true);
  },

  resetFilters() {
    this.query = '';
    this.region = 'all';
    this.statusFilters = ['healthy', 'degraded', 'paused'];
    this.sortKey = 'name';
    this.sortDir = 'asc';
    this.$store.prefs.alertsOnly = false;
    this.recordEvent('Reset filters and sort');
  },
}));

Alpine.start();
`;

export async function buildAlpineWorkbench(page, put) {
  const dir = page('alpine-workbench', 'Alpine', alpineWorkbenchExpected, '#alpine-status');
  put(dir + '/index.html', bodyHtml);
  await build({
    stdin: { contents: appScript, loader: 'js', resolveDir: process.cwd() },
    bundle: true,
    minify: true,
    format: 'esm',
    outfile: dir + '/app.js',
    define: { 'process.env.NODE_ENV': '"production"' },
  });
}
